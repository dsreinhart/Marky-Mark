//
//  UploadLateLabel.swift
//  Markwright
//
//  Status bar note that the last edits are only on this device. Shared by the Mac and the iPad.
//

import SwiftUI

struct UploadLateLabel: View {
    var body: some View {
        Label("Not in iCloud yet", systemImage: "exclamationmark.icloud")
            .foregroundStyle(.orange)
            .help("Your edits are saved on this device but haven\u{2019}t reached iCloud, so other devices don\u{2019}t have them yet.")
    }
}
