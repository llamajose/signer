//! Signing-certificate status: valid, revoked (Apple's OCSP responder),
//! expired, or missing from the team.

use std::time::{Duration, SystemTime, UNIX_EPOCH};

use der::asn1::{Null, ObjectIdentifier, OctetString};
use der::{Decode, Encode};
use isideload::sideload::cert_identity::CertificateIdentity;
use sha1::{Digest, Sha1};
use x509_cert::Certificate;
use x509_cert::ext::pkix::AuthorityInfoAccessSyntax;
use x509_cert::ext::pkix::name::GeneralName;
use x509_cert::spki::AlgorithmIdentifierOwned;
use x509_ocsp::{BasicOcspResponse, CertId, CertStatus, OcspRequest, OcspResponse, OcspResponseStatus, Request, TbsRequest};

use crate::auth::SESSION;
use crate::portal::{MACHINE_NAME, join, spawn};
use crate::storage::ForeignStorage;
use crate::{CoreError, core};

const WWDR_G3: &[u8] = isideload::sideload::cert_identity::APPLE_WWDR_G3_CERTIFICATE_DER;
const OID_SHA1: ObjectIdentifier = ObjectIdentifier::new_unwrap("1.3.14.3.2.26");
const OID_AIA: ObjectIdentifier = ObjectIdentifier::new_unwrap("1.3.6.1.5.5.7.1.1");
const OID_AD_OCSP: ObjectIdentifier = ObjectIdentifier::new_unwrap("1.3.6.1.5.5.7.48.1");
const OID_AD_CA_ISSUERS: ObjectIdentifier = ObjectIdentifier::new_unwrap("1.3.6.1.5.5.7.48.2");
const OID_BASIC_OCSP: ObjectIdentifier = ObjectIdentifier::new_unwrap("1.3.6.1.5.5.7.48.1.1");

#[derive(Debug, Clone, Copy, PartialEq, Eq, uniffi::Enum)]
pub enum CertificateState {
    /// Apple says it's good.
    Valid,
    /// Apple revoked it: apps signed with it stop opening.
    Revoked,
    /// Past its expiry date.
    Expired,
    /// The Apple ID's team has no certificate for Signer's key (revoked or
    /// deleted on the portal). A new one is created on the next signing.
    Missing,
    /// Couldn't reach Apple or read the answer.
    Unknown,
}

#[derive(Debug, Clone, uniffi::Record)]
pub struct CertificateStatus {
    pub state: CertificateState,
    pub common_name: Option<String>,
    pub serial_number: Option<String>,
    /// Unix seconds.
    pub expires_at: Option<i64>,
    /// Unix seconds, when Apple revoked it.
    pub revoked_at: Option<i64>,
    pub detail: Option<String>,
}

impl CertificateStatus {
    fn missing() -> Self {
        CertificateStatus {
            state: CertificateState::Missing,
            common_name: None,
            serial_number: None,
            expires_at: None,
            revoked_at: None,
            detail: Some("No certificate for Signer on this team. A new one is made the next time you sign.".into()),
        }
    }
}

/// Status of the certificate Signer signs with for this Apple ID team.
#[uniffi::export]
pub async fn apple_id_certificate_status(team_id: String) -> Result<CertificateStatus, CoreError> {
    join(spawn(async move {
        let storage = ForeignStorage(core()?.secure_store.clone());
        let certificate = {
            let mut guard = SESSION.lock().await;
            let session = guard.as_mut().ok_or(CoreError::NotSignedIn)?;
            let team = session.team(&team_id)?;
            let email = session.info.email.clone();
            CertificateIdentity::existing(MACHINE_NAME, &email, &mut session.dev, &team, &storage)
                .await
                .map_err(CoreError::auth)?
                .map(|identity| identity.certificate)
        };
        match certificate {
            Some(cert) => Ok(check(&cert).await),
            None => Ok(CertificateStatus::missing()),
        }
    })?)
    .await
}

/// Status of any DER certificate (e.g. one imported from a .p12).
#[uniffi::export]
pub async fn certificate_status(der: Vec<u8>) -> Result<CertificateStatus, CoreError> {
    join(spawn(async move {
        let cert = Certificate::from_der(&der)
            .map_err(|e| CoreError::internal(format!("That certificate can't be read: {e}")))?;
        Ok(check(&cert).await)
    })?)
    .await
}

pub(crate) fn common_name(cert: &Certificate) -> Option<String> {
    let cn = ObjectIdentifier::new_unwrap("2.5.4.3");
    cert.tbs_certificate.subject.0.iter().flat_map(|rdn| rdn.0.iter()).find(|atv| atv.oid == cn).and_then(|atv| {
        der::asn1::Utf8StringRef::try_from(&atv.value)
            .map(|s| s.as_str().to_string())
            .or_else(|_| der::asn1::PrintableStringRef::try_from(&atv.value).map(|s| s.as_str().to_string()))
            .ok()
    })
}

pub(crate) fn serial_hex(cert: &Certificate) -> String {
    let hex: String = cert.tbs_certificate.serial_number.as_bytes().iter().map(|b| format!("{b:02X}")).collect();
    hex.trim_start_matches('0').to_string()
}

fn unix(time: Duration) -> i64 {
    time.as_secs() as i64
}

async fn check(cert: &Certificate) -> CertificateStatus {
    let expires = cert.tbs_certificate.validity.not_after.to_unix_duration();
    let mut status = CertificateStatus {
        state: CertificateState::Unknown,
        common_name: common_name(cert),
        serial_number: Some(serial_hex(cert)),
        expires_at: Some(unix(expires)),
        revoked_at: None,
        detail: None,
    };
    let now = SystemTime::now().duration_since(UNIX_EPOCH).unwrap_or_default();
    if expires < now {
        status.state = CertificateState::Expired;
        return status;
    }
    match ocsp(cert).await {
        Ok((state, revoked_at)) => {
            status.state = state;
            status.revoked_at = revoked_at;
        }
        Err(message) => {
            tracing::warn!("Certificate check failed: {message}");
            status.detail = Some(message);
        }
    }
    status
}

/// URLs from the Authority Information Access extension: (OCSP, CA issuers).
fn aia(cert: &Certificate) -> (Option<String>, Option<String>) {
    let mut ocsp = None;
    let mut issuers = None;
    let Some(ext) = cert.tbs_certificate.extensions.iter().flatten().find(|e| e.extn_id == OID_AIA) else {
        return (None, None);
    };
    if let Ok(aia) = AuthorityInfoAccessSyntax::from_der(ext.extn_value.as_bytes()) {
        for desc in aia.0 {
            if let GeneralName::UniformResourceIdentifier(uri) = &desc.access_location {
                let uri = uri.as_str().to_string();
                if desc.access_method == OID_AD_OCSP && ocsp.is_none() {
                    ocsp = Some(uri);
                } else if desc.access_method == OID_AD_CA_ISSUERS && issuers.is_none() {
                    issuers = Some(uri);
                }
            }
        }
    }
    (ocsp, issuers)
}

/// The CA Issuers URL from the certificate, if any.
pub(crate) fn issuers_url(cert: &Certificate) -> Option<String> {
    aia(cert).1
}

fn client() -> Result<reqwest::Client, String> {
    reqwest::Client::builder()
        .timeout(Duration::from_secs(15))
        .build()
        .map_err(|e| format!("network setup failed: {e}"))
}

pub(crate) async fn issuer_of(cert: &Certificate, issuers_url: Option<String>) -> Result<Certificate, String> {
    let bundled = Certificate::from_der(WWDR_G3).map_err(|e| e.to_string())?;
    if bundled.tbs_certificate.subject == cert.tbs_certificate.issuer {
        return Ok(bundled);
    }
    let url = issuers_url.ok_or("the certificate doesn't say who issued it")?;
    let bytes = client()?
        .get(&url)
        .send()
        .await
        .map_err(|e| format!("couldn't download the issuer certificate: {e}"))?
        .bytes()
        .await
        .map_err(|e| e.to_string())?;
    Certificate::from_der(&bytes).map_err(|e| format!("the issuer certificate can't be read: {e}"))
}

async fn ocsp(cert: &Certificate) -> Result<(CertificateState, Option<i64>), String> {
    let (ocsp_url, issuers_url) = aia(cert);
    let ocsp_url = ocsp_url.ok_or("the certificate has no OCSP address")?;
    let issuer = issuer_of(cert, issuers_url).await?;

    let name_der = cert.tbs_certificate.issuer.to_der().map_err(|e| e.to_string())?;
    let key_bits = issuer.tbs_certificate.subject_public_key_info.subject_public_key.raw_bytes();
    let cert_id = CertId {
        hash_algorithm: AlgorithmIdentifierOwned {
            oid: OID_SHA1,
            parameters: Some(Null.into()),
        },
        issuer_name_hash: OctetString::new(Sha1::digest(&name_der).to_vec()).map_err(|e| e.to_string())?,
        issuer_key_hash: OctetString::new(Sha1::digest(key_bits).to_vec()).map_err(|e| e.to_string())?,
        serial_number: cert.tbs_certificate.serial_number.clone(),
    };
    let request = OcspRequest {
        tbs_request: TbsRequest {
            version: Default::default(),
            requestor_name: None,
            request_list: vec![Request { req_cert: cert_id.clone(), single_request_extensions: None }],
            request_extensions: None,
        },
        optional_signature: None,
    };
    let body = request.to_der().map_err(|e| e.to_string())?;

    let response = client()?
        .post(&ocsp_url)
        .header("Content-Type", "application/ocsp-request")
        .header("Accept", "application/ocsp-response")
        .body(body)
        .send()
        .await
        .map_err(|e| format!("couldn't reach Apple's certificate server: {e}"))?;
    if !response.status().is_success() {
        return Err(format!("Apple's certificate server answered {}", response.status()));
    }
    let bytes = response.bytes().await.map_err(|e| e.to_string())?;
    let parsed = OcspResponse::from_der(&bytes).map_err(|e| format!("unreadable answer: {e}"))?;
    if parsed.response_status != OcspResponseStatus::Successful {
        return Err(format!("Apple's certificate server said {:?}", parsed.response_status));
    }
    let response_bytes = parsed.response_bytes.ok_or("empty answer")?;
    if response_bytes.response_type != OID_BASIC_OCSP {
        return Err("unexpected answer type".into());
    }
    let basic = BasicOcspResponse::from_der(response_bytes.response.as_bytes())
        .map_err(|e| format!("unreadable answer: {e}"))?;
    let single = basic
        .tbs_response_data
        .responses
        .iter()
        .find(|r| r.cert_id.serial_number == cert_id.serial_number)
        .ok_or("the answer doesn't mention this certificate")?;
    Ok(match &single.cert_status {
        CertStatus::Good(_) => (CertificateState::Valid, None),
        CertStatus::Revoked(info) => (
            CertificateState::Revoked,
            Some(info.revocation_time.0.to_unix_duration().as_secs() as i64),
        ),
        CertStatus::Unknown(_) => (CertificateState::Unknown, None),
    })
}

#[cfg(test)]
mod tests {
    /// SIGNER_TEST_CERT=/path/cert.der cargo test -p signer-core certstatus -- --ignored --nocapture
    #[test]
    #[ignore]
    fn checks_a_real_certificate() {
        use der::Decode;
        let _ = rustls::crypto::ring::default_provider().install_default();
        let der = std::fs::read(std::env::var("SIGNER_TEST_CERT").unwrap()).unwrap();
        let cert = x509_cert::Certificate::from_der(&der).unwrap();
        let rt = tokio::runtime::Builder::new_current_thread().enable_all().build().unwrap();
        println!("{:?}", rt.block_on(super::check(&cert)));
    }
}
