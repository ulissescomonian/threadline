import SwiftUI

/// Threadline's signature: three strands (Codex, Claude Code, and the shared
/// library) running from this Mac to the sync space. They rest close together
/// when everything is saved, weave while data moves, and part when the
/// connection needs help.
struct LivingThread: View {
    let mood: SyncStatusPresentation.Mood
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var tension = 1.0
    @State private var gap = 0.0

    var body: some View {
        // Continuous drawing only while a visible sync is running. At rest the
        // view is static and costs nothing.
        TimelineView(.animation(minimumInterval: 1 / 60, paused: mood != .flowing || reduceMotion)) { context in
            StrandCanvas(
                tension: tension,
                gap: gap,
                phase: reduceMotion ? 0 : context.date.timeIntervalSinceReferenceDate.truncatingRemainder(dividingBy: 3_600),
                showsPulses: mood == .flowing && !reduceMotion,
                isMuted: mood == .local
            )
        }
        // The strands dissolve into each endpoint instead of ending in a cut.
        .mask {
            LinearGradient(
                stops: [
                    .init(color: .clear, location: 0), .init(color: .black, location: 0.09),
                    .init(color: .black, location: 0.91), .init(color: .clear, location: 1),
                ],
                startPoint: .leading, endPoint: .trailing
            )
        }
        .onAppear {
            // Settles like a plucked string when the menu opens.
            tension = reduceMotion ? restingTension : 1
            settle(duration: 1.3, bounce: 0.35)
        }
        .onChange(of: mood) { settle(duration: 0.9, bounce: 0.2) }
        .accessibilityHidden(true)
    }

    private var restingTension: Double {
        switch mood {
        case .flowing: 1
        case .waiting: 0.55
        case .calm: 0.36
        case .attention: 0.3
        case .local: 0.12
        }
    }

    private func settle(duration: Double, bounce: Double) {
        withAnimation(reduceMotion ? nil : .spring(duration: duration, bounce: bounce)) {
            tension = restingTension
            gap = mood == .attention ? 1 : 0
        }
    }
}

private struct StrandCanvas: View, @preconcurrency Animatable {
    var tension: Double
    var gap: Double
    let phase: Double
    let showsPulses: Bool
    let isMuted: Bool
    @Environment(\.colorScheme) private var colorScheme

    var animatableData: AnimatablePair<Double, Double> {
        get { AnimatablePair(tension, gap) }
        set { (tension, gap) = (newValue.first, newValue.second) }
    }

    private struct Strand {
        let color: Color
        let offset: Double
        let frequency: Double
        let speed: Double
        let width: CGFloat
    }

    private var strands: [Strand] {
        [
            Strand(color: ThreadlineTheme.codex, offset: 0, frequency: 1.5, speed: 1.9, width: 2),
            Strand(color: ThreadlineTheme.claude, offset: 2.1, frequency: 1.5, speed: 2.3, width: 2),
            Strand(color: ThreadlineTheme.accent, offset: 4.2, frequency: 1.5, speed: 1.6, width: 2.5),
        ]
    }

    var body: some View {
        Canvas { context, size in
            for strand in strands {
                let color = isMuted ? Color.secondary : strand.color
                let path = path(for: strand, in: size)
                context.drawLayer { glow in
                    glow.addFilter(.blur(radius: min(7, size.height * 0.13)))
                    glow.stroke(path, with: .color(color.opacity(colorScheme == .dark ? 0.55 : 0.3)), lineWidth: strand.width * 2.2)
                }
                context.stroke(
                    path,
                    with: .color(color.opacity(isMuted ? 0.45 : 1)),
                    style: StrokeStyle(lineWidth: strand.width, lineCap: .round, lineJoin: .round)
                )
                if showsPulses { drawPulses(on: strand, color: color, in: size, context: context) }
            }
        }
    }

    private func point(on strand: Strand, at x: Double, in size: CGSize) -> CGPoint {
        // Strands always meet at both ends: one library, two places.
        let envelope = pow(sin(.pi * x), 1.2)
        let wave = sin(x * strand.frequency * 2 * .pi + strand.offset + phase * strand.speed)
        let fray = gap * exp(-pow((x - 0.5) / 0.11, 2)) * (strand.offset / 2.1 - 1) * size.height * 0.24
        return CGPoint(
            x: x * size.width,
            y: size.height / 2 + envelope * wave * tension * size.height * 0.3 + fray
        )
    }

    private func path(for strand: Strand, in size: CGSize) -> Path {
        var path = Path()
        let steps = max(48, Int(size.width / 3))
        let opening = gap * 0.055
        var isDrawing = false
        for step in 0...steps {
            let x = Double(step) / Double(steps)
            guard opening == 0 || abs(x - 0.5) > opening else {
                isDrawing = false
                continue
            }
            let next = point(on: strand, at: x, in: size)
            if isDrawing { path.addLine(to: next) } else { path.move(to: next) }
            isDrawing = true
        }
        return path
    }

    private func drawPulses(on strand: Strand, color: Color, in size: CGSize, context: GraphicsContext) {
        for index in 0..<2 {
            let progress = (phase * 0.32 * strand.speed / 2 + strand.offset / 6 + Double(index) / 2)
                .truncatingRemainder(dividingBy: 1)
            let center = point(on: strand, at: progress, in: size)
            let opacity = sin(.pi * progress)
            let radius = 2.4
            context.fill(
                Path(ellipseIn: CGRect(x: center.x - radius, y: center.y - radius, width: radius * 2, height: radius * 2)),
                with: .color(.white.opacity(opacity))
            )
        }
    }
}

extension View {
    /// Liquid Glass where the system provides it, a matching material elsewhere.
    @ViewBuilder
    func threadlineGlass(in shape: some InsettableShape, tint: Color? = nil, interactive: Bool = false) -> some View {
        if #available(macOS 26, *) {
            // The macOS 26 SDK arrived with Swift 6.2; older tools do not know it.
            #if compiler(>=6.2)
            glassEffect(.regular.tint(tint).interactive(interactive), in: shape)
            #else
            background(tint.map { AnyShapeStyle($0) } ?? AnyShapeStyle(.regularMaterial), in: shape)
            #endif
        } else {
            background(tint.map { AnyShapeStyle($0) } ?? AnyShapeStyle(.regularMaterial), in: shape)
                .overlay { shape.strokeBorder(.white.opacity(0.14), lineWidth: 0.5) }
        }
    }
}
