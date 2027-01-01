import ActivityKit
import Foundation
import SwiftUI
import WidgetKit
import NoxActivity

private let activityAccent = Color(red: 0.24, green: 0.82, blue: 0.98)
private let activityBackground = Color(red: 0.035, green: 0.045, blue: 0.075)

struct DownloadLiveActivityWidget: Widget {
    var body: some WidgetConfiguration {
        ActivityConfiguration(for: DownloadActivityAttributes.self) { context in
            DownloadLiveActivityLockScreenView(
                state: context.state,
                isStale: context.isStale
            )
            .activityBackgroundTint(activityBackground)
            .activitySystemActionForegroundColor(.white)
            .widgetURL(DownloadActivityLink.url)
        } dynamicIsland: { context in
            DynamicIsland {
                DynamicIslandExpandedRegion(.leading) {
                    DownloadActivityMark(size: 25)
                        .padding(.leading, 8)
                        .padding(.top, 4)
                }

                DynamicIslandExpandedRegion(.trailing) {
                    DownloadPercentage(progress: context.state.progress, font: .title3)
                        .padding(.trailing, 8)
                        .padding(.top, 4)
                }

                DynamicIslandExpandedRegion(.bottom) {
                    DownloadActivitySummary(state: context.state, isStale: context.isStale)
                        // Keep the title and track inside the curved bottom corners.
                        .padding(.horizontal, 16)
                        .padding(.top, 5)
                        .padding(.bottom, 10)
                }
            } compactLeading: {
                DownloadActivityMark(size: 17)
            } compactTrailing: {
                if context.isStale {
                    Image(systemName: "exclamationmark.circle")
                        .font(.system(size: 14, weight: .semibold))
                        .foregroundStyle(.orange)
                        .accessibilityLabel("Update delayed")
                } else {
                    DownloadPercentage(progress: context.state.progress, font: .footnote)
                }
            } minimal: {
                // iOS uses this same presentation for attached and detached activities.
                DownloadActivityBadge(progress: context.state.progress, isStale: context.isStale)
            }
            .widgetURL(DownloadActivityLink.url)
        }
    }
}

private struct DownloadLiveActivityLockScreenView: View {
    let state: DownloadActivityAttributes.ContentState
    let isStale: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 9) {
            HStack(spacing: 8) {
                DownloadActivityMark(size: 26)
                Text("Nox")
                    .font(.headline)
                    .foregroundStyle(.white)
                Spacer(minLength: 8)
                DownloadPercentage(progress: state.progress, font: .title2)
            }
            DownloadActivitySummary(state: state, isStale: isStale)
        }
        .padding(16)
    }
}

private struct DownloadActivitySummary: View {
    let state: DownloadActivityAttributes.ContentState
    let isStale: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(state.currentTitle)
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(.white)
                .lineLimit(1)
                .truncationMode(.middle)
            if let status = state.executionStatus {
                Text(status)
                    .font(.caption)
                    .foregroundStyle(.orange)
                    .lineLimit(2)
            }

            ProgressView(value: state.progress)
                .progressViewStyle(.linear)
                .tint(isStale ? .gray : activityAccent)
                .accessibilityHidden(true)

            HStack(spacing: 8) {
                Label {
                    Text(state.activeCount, format: .number)
                } icon: {
                    Image(systemName: "tray.and.arrow.down")
                }
                .accessibilityLabel("Active tasks: \(state.activeCount)")

                Spacer(minLength: 6)

                if isStale {
                    Label("Update delayed", systemImage: "exclamationmark.circle")
                        .foregroundStyle(.orange)
                    Text(state.updatedAt, style: .time)
                } else if state.bytesPerSecond > 1 {
                    Text(speedText(state.bytesPerSecond))
                } else if state.downloadingCount == 0 {
                    Label("Queued", systemImage: "clock")
                }
            }
            .font(.caption)
            .monospacedDigit()
            .foregroundStyle(.white.opacity(0.76))
            .lineLimit(1)
        }
    }
}

private struct DownloadPercentage: View {
    let progress: Double
    let font: Font

    var body: some View {
        Text(percentText(progress))
            .font(font.weight(.semibold))
            .monospacedDigit()
            .foregroundStyle(.white)
            .lineLimit(1)
            .minimumScaleFactor(0.8)
    }
}

private struct DownloadActivityBadge: View {
    let progress: Double
    let isStale: Bool

    var body: some View {
        ZStack {
            Circle().strokeBorder(.white.opacity(0.26), lineWidth: 1.5)
            if !isStale {
                Circle()
                    .trim(from: 0, to: CGFloat(progress))
                    .stroke(activityAccent, style: StrokeStyle(lineWidth: 1.5, lineCap: .round))
                    .rotationEffect(.degrees(-90))
                    .padding(0.75)
                DownloadActivityMark(size: 13)
            } else {
                Image(systemName: "exclamationmark")
                    .font(.system(size: 11, weight: .bold))
                    .foregroundStyle(.orange)
            }
        }
        .frame(width: 21, height: 21)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Nox")
        .accessibilityValue(isStale ? Text("Update delayed") : Text(percentText(progress)))
    }
}

private struct DownloadActivityMark: View {
    let size: CGFloat

    var body: some View {
        Image("LiveActivityNoxMark")
            .resizable()
            .scaledToFit()
            .frame(width: size, height: size)
            .clipShape(RoundedRectangle(cornerRadius: size * 0.23, style: .continuous))
            .accessibilityHidden(true)
    }
}

private func percentText(_ progress: Double) -> String {
    let percent = Int((min(max(progress, 0), 1) * 100).rounded())
    return "\(percent)%"
}

private func speedText(_ bytesPerSecond: Double) -> String {
    let formatter = ByteCountFormatter()
    formatter.countStyle = .file
    formatter.allowedUnits = [.useKB, .useMB, .useGB]
    formatter.isAdaptive = true
    return formatter.string(fromByteCount: Int64(max(bytesPerSecond, 0))) + "/s"
}
