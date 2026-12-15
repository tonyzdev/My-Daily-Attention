import SwiftUI

/// The caller owns the summary's meaning and action. Reserve the same row even when the status is absent.
struct ProjectCardLayout<Header: View, Progress: View, Duration: View>: View {
    @ViewBuilder let header: () -> Header
    let progress: Progress?
    @ViewBuilder let duration: () -> Duration

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            header().frame(height: 16)
            if let progress {
                progress.lineLimit(1).frame(height: 16)
            } else {
                Color.clear.frame(height: 16).allowsHitTesting(false).accessibilityHidden(true)
            }
            duration().frame(height: 12)
        }
        .padding(.vertical, 4)
        .frame(maxWidth: .infinity, alignment: .topLeading)
    }
}

enum ProjectCardDisclosure {
    case afterTitle, beforeHandle
}
