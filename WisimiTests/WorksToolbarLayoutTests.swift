import SwiftUI
import Testing
import UIKit
@testable import Wisimi

@Suite("Works Toolbar Layout")
@MainActor
struct WorksToolbarLayoutTests {
    @Test("Source segmented picker keeps its compact intrinsic width under wide proposals")
    func sourceSegmentedPickerStaysCompactUnderWideProposal() {
        let standardProposal = CGSize(width: 320, height: 44)
        let widerProposal = CGSize(width: 440, height: 44)

        let compactHost = UIHostingController(rootView: WorksListView.sourcePicker(selection: .constant(false)))
        let compactAtStandard = compactHost.sizeThatFits(in: standardProposal)
        let compactAtWider = compactHost.sizeThatFits(in: widerProposal)

        let unconstrainedHost = UIHostingController(
            rootView: Picker("作品来源", selection: .constant(false)) {
                Text("在线").tag(false)
                Text("本地").tag(true)
            }
            .pickerStyle(.segmented)
        )
        let unconstrainedAtStandard = unconstrainedHost.sizeThatFits(in: standardProposal)

        #expect(compactAtStandard.width > 0)
        #expect(compactAtStandard.height > 0)
        #expect(compactAtStandard.width < standardProposal.width)
        #expect(compactAtStandard.width < unconstrainedAtStandard.width)
        #expect(abs(compactAtWider.width - compactAtStandard.width) < 1)
    }
}
