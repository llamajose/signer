import SwiftUI

struct AppGroupsView: View {
    @Environment(DevPortalModel.self) private var portal
    @State private var search = ""

    var body: some View {
        TeamIdReader { teamId in
            List {
                let groups = (portal.snapshot?.appGroups ?? [])
                    .filter { PortalFormat.matches(search, $0.identifier, $0.name) }
                    .sorted { $0.identifier < $1.identifier }
                ForEach(groups, id: \.groupId) { group in
                    VStack(alignment: .leading, spacing: 6) {
                        if let name = group.name { Text(name).font(.headline) }
                        CopyRow(title: "Identifier", value: group.identifier)
                        CopyRow(title: "Group ID", value: group.groupId)
                    }
                    .padding(.vertical, 2)
                }
                if groups.isEmpty { Text("No app groups").foregroundStyle(.secondary) }
            }
            .searchable(text: $search, prompt: "Identifier or name")
            .navigationTitle("App Groups")
            .refreshable { await portal.load(teamId: teamId) }
        }
    }
}
