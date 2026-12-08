import AppKit
import SwiftUI

/// Renders template NSImages for the MenuBarExtra icon at `crossProgress` in 0.0...1.0.
enum MenuBarIconRenderer {
    static func renderTemplateImage(crossProgress rawProgress: Double) -> NSImage {
        let p = max(0.0, min(1.0, rawProgress))
        let ptSize = NSSize(width: 18, height: 18)

        let image = NSImage(size: ptSize, flipped: true) { _ in
            guard let ctx = NSGraphicsContext.current?.cgContext else { return false }
            ctx.setAllowsAntialiasing(true)
            ctx.setShouldAntialias(true)
            ctx.setLineCap(.round)
            ctx.setLineJoin(.round)

            // 1. Minimalist headphones headband
            ctx.setStrokeColor(NSColor.black.cgColor)
            ctx.setLineWidth(1.5)
            ctx.beginPath()
            ctx.move(to: CGPoint(x: 2.75, y: 10.25))
            ctx.addLine(to: CGPoint(x: 2.75, y: 9.0))
            ctx.addArc(
                center: CGPoint(x: 9.0, y: 9.0),
                radius: 6.25,
                startAngle: .pi,
                endAngle: 0,
                clockwise: false
            )
            ctx.addLine(to: CGPoint(x: 15.25, y: 10.25))
            ctx.strokePath()

            // 2. Left & right earcups
            ctx.setFillColor(NSColor.black.cgColor)
            let leftCup = CGPath(
                roundedRect: CGRect(x: 1.75, y: 9.75, width: 2.5, height: 4.75),
                cornerWidth: 1.25,
                cornerHeight: 1.25,
                transform: nil
            )
            let rightCup = CGPath(
                roundedRect: CGRect(x: 13.75, y: 9.75, width: 2.5, height: 4.75),
                cornerWidth: 1.25,
                cornerHeight: 1.25,
                transform: nil
            )
            ctx.addPath(leftCup)
            ctx.addPath(rightCup)
            ctx.fillPath()

            // 3. Musical note inside headphones
            let noteAlpha = CGFloat(1.0 - 0.62 * p)
            ctx.setStrokeColor(NSColor.black.withAlphaComponent(noteAlpha).cgColor)
            ctx.setFillColor(NSColor.black.withAlphaComponent(noteAlpha).cgColor)
            ctx.setLineWidth(1.42)
            ctx.beginPath()
            ctx.move(to: CGPoint(x: 9.6, y: 12.6))
            ctx.addLine(to: CGPoint(x: 9.6, y: 7.65))
            ctx.addLine(to: CGPoint(x: 11.75, y: 7.1))
            ctx.strokePath()

            let noteHeadRect = CGRect(x: 6.75, y: 11.35, width: 2.8, height: 2.8)
            ctx.fillEllipse(in: noteHeadRect)

            // 4. Animated X cross over the note
            if p > 0.001 {
                let stroke1 = CGFloat(min(1.0, p / 0.58))
                let stroke2 = CGFloat(max(0.0, min(1.0, (p - 0.35) / 0.65)))

                ctx.setStrokeColor(NSColor.black.cgColor)
                ctx.setLineWidth(1.65)

                if stroke1 > 0.01 {
                    let x0: CGFloat = 6.65, y0: CGFloat = 8.15
                    let x1: CGFloat = 11.35, y1: CGFloat = 12.85
                    ctx.beginPath()
                    ctx.move(to: CGPoint(x: x0, y: y0))
                    ctx.addLine(to: CGPoint(x: x0 + (x1 - x0) * stroke1, y: y0 + (y1 - y0) * stroke1))
                    ctx.strokePath()
                }

                if stroke2 > 0.01 {
                    let x0: CGFloat = 11.35, y0: CGFloat = 8.15
                    let x1: CGFloat = 6.65, y1: CGFloat = 12.85
                    ctx.beginPath()
                    ctx.move(to: CGPoint(x: x0, y: y0))
                    ctx.addLine(to: CGPoint(x: x0 + (x1 - x0) * stroke2, y: y0 + (y1 - y0) * stroke2))
                    ctx.strokePath()
                }
            }

            return true
        }

        image.isTemplate = true
        return image
    }
}

/// Drives a smooth 240ms ease-in-out transition between Idle and Active menu bar icons.
/// Uses zero CPU when not transitioning.
@Observable
final class MenuBarIconAnimator {
    var currentImage: NSImage = MenuBarIconRenderer.renderTemplateImage(crossProgress: 0.0)

    private var progress: Double = 0.0
    private var target: Double = 0.0
    private var timer: Timer?

    func setActive(_ active: Bool) {
        let newTarget = active ? 1.0 : 0.0
        guard abs(newTarget - target) > 0.001 else { return }
        target = newTarget
        startTransition()
    }

    private func startTransition() {
        timer?.invalidate()
        let startProgress = progress
        let endProgress = target
        let startTime = CFAbsoluteTimeGetCurrent()
        let duration = 0.24

        let newTimer = Timer(timeInterval: 1.0 / 60.0, repeats: true) { [weak self] t in
            Task { @MainActor [weak self] in
                guard let self else {
                    t.invalidate()
                    return
                }
                let elapsed = CFAbsoluteTimeGetCurrent() - startTime
                let raw = min(1.0, max(0.0, elapsed / duration))
                // Cubic ease-in-out
                let eased = raw < 0.5
                    ? 4.0 * raw * raw * raw
                    : 1.0 - pow(-2.0 * raw + 2.0, 3.0) / 2.0

                self.progress = startProgress + (endProgress - startProgress) * eased
                self.currentImage = MenuBarIconRenderer.renderTemplateImage(crossProgress: self.progress)

                if raw >= 1.0 {
                    self.progress = endProgress
                    self.currentImage = MenuBarIconRenderer.renderTemplateImage(crossProgress: endProgress)
                    t.invalidate()
                    self.timer = nil
                }
            }
        }
        RunLoop.main.add(newTimer, forMode: .common)
        self.timer = newTimer
    }
}

/// Unified minimalist brand icon for the main window header, matching the flat AppIcon & Menu Bar SVG.
struct TurnDownBrandIcon: View {
    let isActive: Bool
    let isBypassed: Bool

    private var showCross: Bool {
        isActive && !isBypassed
    }

    private var noteColor: Color {
        if isActive && !isBypassed {
            return Color(red: 0.35, green: 0.80, blue: 0.98).opacity(0.45)
        } else if isBypassed {
            return .orange
        } else {
            return Color(red: 0.35, green: 0.80, blue: 0.98)
        }
    }

    var body: some View {
        ZStack {
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .fill(Color(red: 0.094, green: 0.106, blue: 0.141)) // #181B24 matching AppIcon

            // Minimalist headphones
            HeadphonesShape()
                .stroke(Color.white, style: StrokeStyle(lineWidth: 2.3, lineCap: .round, lineJoin: .round))
                .padding(6.5)

            // Earcups
            HStack {
                RoundedRectangle(cornerRadius: 2.0, style: .continuous)
                    .fill(Color.white)
                    .frame(width: 4.0, height: 8.5)
                Spacer()
                RoundedRectangle(cornerRadius: 2.0, style: .continuous)
                    .fill(Color.white)
                    .frame(width: 4.0, height: 8.5)
            }
            .padding(.horizontal, 5.2)
            .padding(.top, 7.5)

            // Flat musical note
            MusicalNoteShape()
                .stroke(noteColor, style: StrokeStyle(lineWidth: 2.0, lineCap: .round, lineJoin: .round))
                .padding(6.5)
                .animation(.easeInOut(duration: 0.24), value: showCross)

            Circle()
                .fill(noteColor)
                .frame(width: 4.6, height: 4.6)
                .offset(x: -1.4, y: 4.8)
                .animation(.easeInOut(duration: 0.24), value: showCross)

            // Animated X cross over the note when actively removing BGM
            SlashOneShape()
                .trim(from: 0, to: showCross ? 1 : 0)
                .stroke(Color.white, style: StrokeStyle(lineWidth: 2.1, lineCap: .round))
                .padding(10.5)
                .offset(y: 1.5)
                .animation(.easeInOut(duration: 0.22), value: showCross)

            SlashTwoShape()
                .trim(from: 0, to: showCross ? 1 : 0)
                .stroke(Color.white, style: StrokeStyle(lineWidth: 2.1, lineCap: .round))
                .padding(10.5)
                .offset(y: 1.5)
                .animation(.easeInOut(duration: 0.22).delay(showCross ? 0.06 : 0.0), value: showCross)
        }
        .frame(width: 34, height: 34)
    }
}

private struct HeadphonesShape: Shape {
    func path(in rect: CGRect) -> Path {
        var path = Path()
        let r = rect.width * 0.45
        let cx = rect.midX
        let cy = rect.midY + rect.height * 0.02
        path.move(to: CGPoint(x: cx - r, y: cy + r * 0.22))
        path.addLine(to: CGPoint(x: cx - r, y: cy))
        path.addArc(
            center: CGPoint(x: cx, y: cy),
            radius: r,
            startAngle: .degrees(180),
            endAngle: .degrees(0),
            clockwise: false
        )
        path.addLine(to: CGPoint(x: cx + r, y: cy + r * 0.22))
        return path
    }
}

private struct MusicalNoteShape: Shape {
    func path(in rect: CGRect) -> Path {
        var path = Path()
        let stemX = rect.midX + rect.width * 0.06
        let topY = rect.midY - rect.height * 0.14
        let botY = rect.midY + rect.height * 0.28
        path.move(to: CGPoint(x: stemX, y: botY))
        path.addLine(to: CGPoint(x: stemX, y: topY))
        path.addLine(to: CGPoint(x: stemX + rect.width * 0.20, y: topY - rect.height * 0.06))
        return path
    }
}

private struct SlashOneShape: Shape {
    func path(in rect: CGRect) -> Path {
        var path = Path()
        path.move(to: CGPoint(x: rect.minX, y: rect.minY))
        path.addLine(to: CGPoint(x: rect.maxX, y: rect.maxY))
        return path
    }
}

private struct SlashTwoShape: Shape {
    func path(in rect: CGRect) -> Path {
        var path = Path()
        path.move(to: CGPoint(x: rect.maxX, y: rect.minY))
        path.addLine(to: CGPoint(x: rect.minX, y: rect.maxY))
        return path
    }
}
