import Testing
@testable import Wingsuit

extension AllChecks.ModelChecks {
    @Test func modelSharingNoticeNamesTheRecipient() {
        for provider in ProviderKind.allCases where provider.needsKey {
            let notice = provider.sharingNotice(source: "Other server")
            #expect(notice == "\(provider.name) receives your requests and any shared screen content.")
            #expect(!notice.contains(provider.host))
        }
        for server in LocalServer.known {
            let notice = ProviderKind.local.sharingNotice(source: server.name)
            #expect(notice.contains("\(server.name) on this Mac receives your requests and any shared screen content."))
            #expect(notice.contains("can forward data off this Mac"))
            #expect(!notice.contains(server.baseURL))
        }
    }
}
