//! Minimal Mach-O load-command editor for tweak injection.
//!
//! Edits happen in place inside the header padding (between the end of the
//! load commands and the first section), so file offsets never move. Works on
//! thin 64-bit Mach-O files and fat (universal) files, slice by slice.

use crate::CoreError;

const MH_MAGIC_64: u32 = 0xfeed_facf;
const MH_MAGIC: u32 = 0xfeed_face;
const FAT_MAGIC: u32 = 0xcafe_babe;
const FAT_MAGIC_64: u32 = 0xcafe_babf;
const HEADER_64: usize = 32;

pub const LC_SEGMENT_64: u32 = 0x19;
pub const LC_LOAD_DYLIB: u32 = 0xc;
pub const LC_ID_DYLIB: u32 = 0xd;
pub const LC_LOAD_WEAK_DYLIB: u32 = 0x8000_0018;
pub const LC_REEXPORT_DYLIB: u32 = 0x8000_001f;
pub const LC_LAZY_LOAD_DYLIB: u32 = 0x20;
pub const LC_LOAD_UPWARD_DYLIB: u32 = 0x8000_0023;
pub const LC_RPATH: u32 = 0x8000_001c;
pub const LC_ENCRYPTION_INFO_64: u32 = 0x2c;

const DYLIB_LOADS: [u32; 5] =
    [LC_LOAD_DYLIB, LC_LOAD_WEAK_DYLIB, LC_REEXPORT_DYLIB, LC_LAZY_LOAD_DYLIB, LC_LOAD_UPWARD_DYLIB];

fn err(msg: impl Into<String>) -> CoreError {
    CoreError::Internal { message: msg.into() }
}

fn u32_le(b: &[u8], at: usize) -> u32 {
    u32::from_le_bytes(b[at..at + 4].try_into().unwrap())
}
fn u64_le(b: &[u8], at: usize) -> u64 {
    u64::from_le_bytes(b[at..at + 8].try_into().unwrap())
}
fn u32_be(b: &[u8], at: usize) -> u32 {
    u32::from_be_bytes(b[at..at + 4].try_into().unwrap())
}
fn u64_be(b: &[u8], at: usize) -> u64 {
    u64::from_be_bytes(b[at..at + 8].try_into().unwrap())
}

#[derive(Debug, Clone)]
pub struct LoadCommand {
    pub cmd: u32,
    /// Whole command, including cmd/cmdsize.
    pub data: Vec<u8>,
}

impl LoadCommand {
    /// Path stored in a dylib or rpath command.
    pub fn path(&self) -> Option<String> {
        let offset = match self.cmd {
            c if DYLIB_LOADS.contains(&c) || c == LC_ID_DYLIB => u32_le(&self.data, 8) as usize,
            LC_RPATH => u32_le(&self.data, 8) as usize,
            _ => return None,
        };
        let bytes = self.data.get(offset..)?;
        let end = bytes.iter().position(|&b| b == 0).unwrap_or(bytes.len());
        Some(String::from_utf8_lossy(&bytes[..end]).into_owned())
    }

    pub fn is_dylib_load(&self) -> bool {
        DYLIB_LOADS.contains(&self.cmd)
    }

    fn padded(header: Vec<u8>, path: &str) -> Vec<u8> {
        let mut data = header;
        data.extend_from_slice(path.as_bytes());
        data.push(0);
        while data.len() % 8 != 0 {
            data.push(0);
        }
        let size = data.len() as u32;
        data[4..8].copy_from_slice(&size.to_le_bytes());
        data
    }

    pub fn dylib(cmd: u32, path: &str) -> Self {
        let mut header = Vec::with_capacity(24);
        header.extend_from_slice(&cmd.to_le_bytes());
        header.extend_from_slice(&0u32.to_le_bytes()); // cmdsize, filled in
        header.extend_from_slice(&24u32.to_le_bytes()); // name offset
        header.extend_from_slice(&2u32.to_le_bytes()); // timestamp
        header.extend_from_slice(&0x0001_0000u32.to_le_bytes()); // current 1.0.0
        header.extend_from_slice(&0x0001_0000u32.to_le_bytes()); // compat 1.0.0
        LoadCommand { cmd, data: Self::padded(header, path) }
    }

    pub fn rpath(path: &str) -> Self {
        let mut header = Vec::with_capacity(12);
        header.extend_from_slice(&LC_RPATH.to_le_bytes());
        header.extend_from_slice(&0u32.to_le_bytes());
        header.extend_from_slice(&12u32.to_le_bytes());
        LoadCommand { cmd: LC_RPATH, data: Self::padded(header, path) }
    }

    /// Same command with a different path (keeps versions/timestamp).
    pub fn with_path(&self, path: &str) -> Self {
        match self.cmd {
            LC_RPATH => Self::rpath(path),
            _ => {
                let header = self.data[..24].to_vec();
                LoadCommand { cmd: self.cmd, data: Self::padded(header, path) }
            }
        }
    }
}

/// One 64-bit Mach-O image inside a file.
pub struct Slice<'a> {
    bytes: &'a mut [u8],
    pub commands: Vec<LoadCommand>,
    /// Bytes available for load commands (header padding limit).
    limit: usize,
    old_size: usize,
}

impl<'a> Slice<'a> {
    fn parse(bytes: &'a mut [u8]) -> Result<Self, CoreError> {
        if bytes.len() < HEADER_64 {
            return Err(err("Mach-O file is truncated"));
        }
        match u32_le(bytes, 0) {
            MH_MAGIC_64 => {}
            MH_MAGIC => return Err(err("32-bit binaries aren't supported")),
            _ => return Err(err("Not a Mach-O binary")),
        }
        let ncmds = u32_le(bytes, 16) as usize;
        let sizeofcmds = u32_le(bytes, 20) as usize;
        if HEADER_64 + sizeofcmds > bytes.len() {
            return Err(err("Mach-O load commands are truncated"));
        }
        let mut commands = Vec::with_capacity(ncmds);
        let mut at = HEADER_64;
        let mut limit = bytes.len();
        for _ in 0..ncmds {
            let cmd = u32_le(bytes, at);
            let size = u32_le(bytes, at + 4) as usize;
            if size < 8 || at + size > HEADER_64 + sizeofcmds {
                return Err(err("Malformed Mach-O load command"));
            }
            let data = bytes[at..at + size].to_vec();
            if cmd == LC_SEGMENT_64 {
                let fileoff = u64_le(&data, 40) as usize;
                let filesize = u64_le(&data, 48) as usize;
                let nsects = u32_le(&data, 64) as usize;
                for i in 0..nsects {
                    let s = 72 + i * 80;
                    if s + 80 > data.len() {
                        break;
                    }
                    let offset = u32_le(&data, s + 48) as usize;
                    let flags = u32_le(&data, s + 64);
                    let zerofill = matches!(flags & 0xff, 0x1 | 0xc | 0x12);
                    if offset > 0 && !zerofill {
                        limit = limit.min(offset);
                    }
                }
                if nsects == 0 && fileoff > 0 && filesize > 0 {
                    limit = limit.min(fileoff);
                }
            }
            commands.push(LoadCommand { cmd, data });
            at += size;
        }
        Ok(Slice { bytes, commands, limit, old_size: sizeofcmds })
    }

    pub fn is_encrypted(&self) -> bool {
        self.commands
            .iter()
            .any(|c| c.cmd == LC_ENCRYPTION_INFO_64 && c.data.len() >= 20 && u32_le(&c.data, 16) != 0)
    }

    pub fn dylib_paths(&self) -> Vec<String> {
        self.commands.iter().filter(|c| c.is_dylib_load()).filter_map(LoadCommand::path).collect()
    }

    pub fn has_rpath(&self, path: &str) -> bool {
        self.commands.iter().any(|c| c.cmd == LC_RPATH && c.path().as_deref() == Some(path))
    }

    /// Adds a load command unless the same path is already loaded. Returns true if added.
    pub fn add_dylib(&mut self, path: &str) -> bool {
        if self.dylib_paths().iter().any(|p| p == path) {
            return false;
        }
        self.commands.push(LoadCommand::dylib(LC_LOAD_DYLIB, path));
        true
    }

    pub fn add_rpath(&mut self, path: &str) -> bool {
        if self.has_rpath(path) {
            return false;
        }
        self.commands.push(LoadCommand::rpath(path));
        true
    }

    /// Rewrites dylib load paths (and LC_ID_DYLIB) where `map` returns Some.
    pub fn rewrite_paths(&mut self, map: impl Fn(&str) -> Option<String>) -> usize {
        let mut changed = 0;
        for c in self.commands.iter_mut() {
            if !(c.is_dylib_load() || c.cmd == LC_ID_DYLIB) {
                continue;
            }
            if let Some(old) = c.path()
                && let Some(new) = map(&old)
                && new != old
            {
                *c = c.with_path(&new);
                changed += 1;
            }
        }
        changed
    }

    pub fn set_id(&mut self, path: &str) {
        for c in self.commands.iter_mut() {
            if c.cmd == LC_ID_DYLIB {
                *c = c.with_path(path);
            }
        }
    }

    /// Writes the commands back into the header.
    fn commit(self) -> Result<(), CoreError> {
        let total: usize = self.commands.iter().map(|c| c.data.len()).sum();
        if HEADER_64 + total > self.limit {
            return Err(err(format!(
                "Not enough space in the Mach-O header to add load commands ({} bytes needed, {} free)",
                total,
                self.limit.saturating_sub(HEADER_64)
            )));
        }
        let mut at = HEADER_64;
        for c in &self.commands {
            self.bytes[at..at + c.data.len()].copy_from_slice(&c.data);
            at += c.data.len();
        }
        // Clear whatever the old, longer command list left behind.
        let old_end = HEADER_64 + self.old_size;
        if old_end > at {
            self.bytes[at..old_end].fill(0);
        }
        self.bytes[16..20].copy_from_slice(&(self.commands.len() as u32).to_le_bytes());
        self.bytes[20..24].copy_from_slice(&(total as u32).to_le_bytes());
        Ok(())
    }
}

/// Byte ranges of each 64-bit slice in a thin or fat file.
fn slice_ranges(bytes: &[u8]) -> Result<Vec<(usize, usize)>, CoreError> {
    if bytes.len() < 8 {
        return Err(err("Not a Mach-O binary"));
    }
    match u32_be(bytes, 0) {
        FAT_MAGIC | FAT_MAGIC_64 => {
            let is64 = u32_be(bytes, 0) == FAT_MAGIC_64;
            let n = u32_be(bytes, 4) as usize;
            let entry = if is64 { 32 } else { 20 };
            let mut ranges = Vec::with_capacity(n);
            for i in 0..n {
                let at = 8 + i * entry;
                if at + entry > bytes.len() {
                    return Err(err("Fat Mach-O header is truncated"));
                }
                let (offset, size) = if is64 {
                    (u64_be(bytes, at + 8) as usize, u64_be(bytes, at + 16) as usize)
                } else {
                    (u32_be(bytes, at + 8) as usize, u32_be(bytes, at + 12) as usize)
                };
                if offset + size > bytes.len() {
                    return Err(err("Fat Mach-O slice runs past the end of the file"));
                }
                ranges.push((offset, offset + size));
            }
            Ok(ranges)
        }
        _ => Ok(vec![(0, bytes.len())]),
    }
}

pub fn is_macho(bytes: &[u8]) -> bool {
    bytes.len() >= 4
        && (matches!(u32_be(bytes, 0), FAT_MAGIC | FAT_MAGIC_64)
            || matches!(u32_le(bytes, 0), MH_MAGIC_64 | MH_MAGIC))
}

/// Runs `edit` on every slice, then writes changes back.
pub fn edit(bytes: &mut [u8], mut edit: impl FnMut(&mut Slice) -> Result<(), CoreError>) -> Result<(), CoreError> {
    for (start, end) in slice_ranges(bytes)? {
        let mut slice = Slice::parse(&mut bytes[start..end])?;
        edit(&mut slice)?;
        slice.commit()?;
    }
    Ok(())
}

/// Read-only look at every slice.
pub fn inspect<T>(bytes: &[u8], mut look: impl FnMut(&Slice) -> T) -> Result<Vec<T>, CoreError> {
    let mut copy = bytes.to_vec();
    let mut out = Vec::new();
    for (start, end) in slice_ranges(&copy.clone())? {
        let slice = Slice::parse(&mut copy[start..end])?;
        out.push(look(&slice));
    }
    Ok(out)
}

#[cfg(test)]
mod tests {
    use super::*;

    /// A tiny thin arm64 dylib-shaped Mach-O: header + one segment with one
    /// section at file offset 0x400, leaving padding for new commands.
    fn fake_macho(extra: &[LoadCommand]) -> Vec<u8> {
        let mut seg = Vec::new();
        seg.extend_from_slice(&LC_SEGMENT_64.to_le_bytes());
        seg.extend_from_slice(&(72u32 + 80).to_le_bytes());
        seg.extend_from_slice(b"__TEXT\0\0\0\0\0\0\0\0\0\0");
        seg.extend_from_slice(&0u64.to_le_bytes()); // vmaddr
        seg.extend_from_slice(&0x1000u64.to_le_bytes()); // vmsize
        seg.extend_from_slice(&0u64.to_le_bytes()); // fileoff
        seg.extend_from_slice(&0x1000u64.to_le_bytes()); // filesize
        seg.extend_from_slice(&5u32.to_le_bytes());
        seg.extend_from_slice(&5u32.to_le_bytes());
        seg.extend_from_slice(&1u32.to_le_bytes()); // nsects
        seg.extend_from_slice(&0u32.to_le_bytes());
        let mut sect = vec![0u8; 80];
        sect[..6].copy_from_slice(b"__text");
        sect[16..22].copy_from_slice(b"__TEXT");
        sect[48..52].copy_from_slice(&0x400u32.to_le_bytes()); // offset
        seg.extend_from_slice(&sect);

        let mut cmds = vec![LoadCommand { cmd: LC_SEGMENT_64, data: seg }];
        cmds.extend_from_slice(extra);
        let size: usize = cmds.iter().map(|c| c.data.len()).sum();
        let mut out = vec![0u8; 0x1000];
        out[0..4].copy_from_slice(&MH_MAGIC_64.to_le_bytes());
        out[4..8].copy_from_slice(&0x0100_000cu32.to_le_bytes()); // arm64
        out[12..16].copy_from_slice(&6u32.to_le_bytes()); // MH_DYLIB
        out[16..20].copy_from_slice(&(cmds.len() as u32).to_le_bytes());
        out[20..24].copy_from_slice(&(size as u32).to_le_bytes());
        let mut at = HEADER_64;
        for c in &cmds {
            out[at..at + c.data.len()].copy_from_slice(&c.data);
            at += c.data.len();
        }
        out
    }

    #[test]
    fn adds_and_rewrites_dylibs() {
        let mut bin = fake_macho(&[
            LoadCommand::dylib(LC_ID_DYLIB, "/Library/MobileSubstrate/DynamicLibraries/Tweak.dylib"),
            LoadCommand::dylib(LC_LOAD_DYLIB, "/Library/Frameworks/CydiaSubstrate.framework/CydiaSubstrate"),
        ]);
        edit(&mut bin, |s| {
            assert!(s.add_dylib("@rpath/libFoo.dylib"));
            assert!(!s.add_dylib("@rpath/libFoo.dylib"));
            s.add_rpath("@executable_path/Frameworks");
            s.set_id("@rpath/Tweak.dylib");
            let n = s.rewrite_paths(|p| p.contains("CydiaSubstrate").then(|| "@rpath/libellekit.dylib".into()));
            assert_eq!(n, 1);
            Ok(())
        })
        .unwrap();
        let paths = inspect(&bin, |s| s.dylib_paths()).unwrap().remove(0);
        assert_eq!(paths, vec!["@rpath/libellekit.dylib", "@rpath/libFoo.dylib"]);
        let has_rpath = inspect(&bin, |s| s.has_rpath("@executable_path/Frameworks")).unwrap()[0];
        assert!(has_rpath);
        let id = inspect(&bin, |s| s.commands.iter().find(|c| c.cmd == LC_ID_DYLIB).and_then(|c| c.path())).unwrap();
        assert_eq!(id[0].as_deref(), Some("@rpath/Tweak.dylib"));
    }

    #[test]
    fn refuses_when_header_is_full() {
        let mut bin = fake_macho(&[]);
        let long = "x".repeat(2000);
        let result = edit(&mut bin, |s| {
            s.add_dylib(&long);
            Ok(())
        });
        assert!(result.unwrap_err().to_string().contains("Not enough space"));
    }

    #[test]
    fn handles_fat_files() {
        let thin = fake_macho(&[]);
        let mut fat = vec![0u8; 0x4000];
        fat[0..4].copy_from_slice(&FAT_MAGIC.to_be_bytes());
        fat[4..8].copy_from_slice(&2u32.to_be_bytes());
        for (i, off) in [0x1000u32, 0x2000].iter().enumerate() {
            let at = 8 + i * 20;
            fat[at + 8..at + 12].copy_from_slice(&off.to_be_bytes());
            fat[at + 12..at + 16].copy_from_slice(&(thin.len() as u32).to_be_bytes());
            fat[*off as usize..*off as usize + thin.len()].copy_from_slice(&thin);
        }
        edit(&mut fat, |s| {
            s.add_dylib("@rpath/X.dylib");
            Ok(())
        })
        .unwrap();
        let all = inspect(&fat, |s| s.dylib_paths()).unwrap();
        assert_eq!(all, vec![vec!["@rpath/X.dylib".to_string()], vec!["@rpath/X.dylib".to_string()]]);
    }

    #[test]
    fn detects_encryption() {
        let mut enc = vec![0u8; 24];
        enc[0..4].copy_from_slice(&LC_ENCRYPTION_INFO_64.to_le_bytes());
        enc[4..8].copy_from_slice(&24u32.to_le_bytes());
        enc[16..20].copy_from_slice(&1u32.to_le_bytes()); // cryptid
        let bin = fake_macho(&[LoadCommand { cmd: LC_ENCRYPTION_INFO_64, data: enc }]);
        assert!(inspect(&bin, |s| s.is_encrypted()).unwrap()[0]);
        assert!(!is_macho(b"nope"));
        assert!(is_macho(&bin));
    }
}


// ---------- embedded entitlements ----------

const LC_CODE_SIGNATURE: u32 = 0x1d;
const CSMAGIC_EMBEDDED_SIGNATURE: u32 = 0xfade_0cc0;
const CSMAGIC_EMBEDDED_ENTITLEMENTS: u32 = 0xfade_7171;
const CSSLOT_ENTITLEMENTS: u32 = 5;
const CPU_TYPE_ARM64: u32 = 0x0100_000c;

fn be32(b: &[u8], at: usize) -> Option<u32> {
    Some(u32::from_be_bytes(b.get(at..at + 4)?.try_into().ok()?))
}

fn le32(b: &[u8], at: usize) -> Option<u32> {
    Some(u32::from_le_bytes(b.get(at..at + 4)?.try_into().ok()?))
}

/// Discards exactly `n` bytes from a stream.
fn skip<R: std::io::Read>(r: &mut R, n: u64) -> Option<()> {
    let copied = std::io::copy(&mut std::io::Read::take(&mut *r, n), &mut std::io::sink()).ok()?;
    (copied == n).then_some(())
}

/// Entitlement keys embedded in a Mach-O's code signature (values that are
/// `false` are left out). Streams the file, so a zip entry can be read without
/// unpacking it: only the header, load commands and signature are kept.
/// Returns None for unsigned files and files signed without entitlements.
pub fn embedded_entitlements<R: std::io::Read>(mut r: R) -> Option<Vec<String>> {
    let mut pos: u64 = 0;
    let mut head = [0u8; 8];
    r.read_exact(&mut head).ok()?;
    pos += 8;

    // Fat file: jump to the arm64 slice (or the first one).
    let mut slice_off: u64 = 0;
    let fat = be32(&head, 0)?;
    if fat == FAT_MAGIC || fat == FAT_MAGIC_64 {
        let count = be32(&head, 4)? as usize;
        if count == 0 || count > 16 {
            return None;
        }
        let entry = if fat == FAT_MAGIC_64 { 32 } else { 20 };
        let mut table = vec![0u8; count * entry];
        r.read_exact(&mut table).ok()?;
        pos += table.len() as u64;
        let mut chosen = None;
        for i in 0..count {
            let e = &table[i * entry..];
            let cpu = be32(e, 0)?;
            let off = if entry == 32 {
                u64::from_be_bytes(e.get(8..16)?.try_into().ok()?)
            } else {
                be32(e, 8)? as u64
            };
            if chosen.is_none() || cpu == CPU_TYPE_ARM64 {
                chosen = Some(off);
            }
            if cpu == CPU_TYPE_ARM64 {
                break;
            }
        }
        slice_off = chosen?;
        skip(&mut r, slice_off.checked_sub(pos)?)?;
        pos = slice_off;
        r.read_exact(&mut head).ok()?;
        pos += 8;
    }

    let header_len = match le32(&head, 0)? {
        MH_MAGIC_64 => 32,
        MH_MAGIC => 28,
        _ => return None,
    };
    let mut rest = vec![0u8; header_len - 8];
    r.read_exact(&mut rest).ok()?;
    pos += rest.len() as u64;
    let ncmds = le32(&rest, 8)? as usize; // header offset 16
    let sizeofcmds = le32(&rest, 12)? as usize; // header offset 20
    if sizeofcmds > 8 << 20 {
        return None;
    }
    let mut cmds = vec![0u8; sizeofcmds];
    r.read_exact(&mut cmds).ok()?;
    pos += sizeofcmds as u64;

    let mut signature = None;
    let mut at = 0usize;
    for _ in 0..ncmds {
        let cmd = le32(&cmds, at)?;
        let size = le32(&cmds, at + 4)? as usize;
        if cmd == LC_CODE_SIGNATURE {
            signature = Some((le32(&cmds, at + 8)? as u64, le32(&cmds, at + 12)? as usize));
            break;
        }
        if size < 8 {
            return None;
        }
        at += size;
    }
    let (dataoff, datasize) = signature?;
    if datasize > 32 << 20 {
        return None;
    }
    skip(&mut r, (slice_off + dataoff).checked_sub(pos)?)?;
    let mut blob = vec![0u8; datasize];
    r.read_exact(&mut blob).ok()?;

    if be32(&blob, 0)? != CSMAGIC_EMBEDDED_SIGNATURE {
        return None;
    }
    let count = be32(&blob, 8)? as usize;
    for i in 0..count.min(64) {
        let kind = be32(&blob, 12 + i * 8)?;
        let offset = be32(&blob, 16 + i * 8)? as usize;
        if kind != CSSLOT_ENTITLEMENTS || be32(&blob, offset)? != CSMAGIC_EMBEDDED_ENTITLEMENTS {
            continue;
        }
        let length = be32(&blob, offset + 4)? as usize;
        let xml = blob.get(offset + 8..offset + length)?;
        let dict = plist::Value::from_reader_xml(xml).ok()?.into_dictionary()?;
        return Some(
            dict.into_iter()
                .filter(|(_, v)| !matches!(v, plist::Value::Boolean(false)))
                .map(|(k, _)| k)
                .collect(),
        );
    }
    None
}

#[cfg(test)]
mod entitlement_tests {
    /// Run with SIGNER_TEST_BINARY=/path/to/Mach-O cargo test -- --nocapture --ignored
    #[test]
    #[ignore]
    fn reads_entitlements_from_file() {
        let path = std::env::var("SIGNER_TEST_BINARY").expect("set SIGNER_TEST_BINARY");
        let file = std::fs::File::open(path).unwrap();
        println!("{:?}", super::embedded_entitlements(std::io::BufReader::new(file)));
    }
}
