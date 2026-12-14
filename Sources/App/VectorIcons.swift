import SwiftUI

/// Every icon in the app is a vector path drawn here — the brief rules out emoji, and a drawn path keeps the
/// same weight at 22 pt in the header and at 46 pt on a tile.
enum VectorIcon {
    case bot
    case box
    case cursor
    case chip
    case bag
    case logo
    case terminal
    case screen
    case gear
    case layers

    /// Coordinates are 0…24, then scaled to the frame the view asks for.
    func path(in size: CGSize) -> Path {
        let s = min(size.width, size.height) / 24.0
        func p(_ x: CGFloat, _ y: CGFloat) -> CGPoint { CGPoint(x: x * s, y: y * s) }
        var path = Path()
        switch self {
        case .bot, .logo:
            // Antenna, head, two eyes, mouth.
            path.move(to: p(12, 2.5)); path.addLine(to: p(12, 5.5))
            path.addEllipse(in: CGRect(x: 10.8 * s, y: 1.0 * s, width: 2.4 * s, height: 2.4 * s))
            path.addRoundedRect(in: CGRect(x: 3.5 * s, y: 5.5 * s, width: 17 * s, height: 13 * s),
                                cornerSize: CGSize(width: 4 * s, height: 4 * s))
            path.addEllipse(in: CGRect(x: 8 * s, y: 10 * s, width: 2.2 * s, height: 2.2 * s))
            path.addEllipse(in: CGRect(x: 13.8 * s, y: 10 * s, width: 2.2 * s, height: 2.2 * s))
            path.move(to: p(9, 14.6)); path.addLine(to: p(15, 14.6))
            // Feet.
            path.move(to: p(7.5, 18.5)); path.addLine(to: p(7.5, 21.0))
            path.move(to: p(16.5, 18.5)); path.addLine(to: p(16.5, 21.0))

        case .box:
            // Isometric cube: top face and two side faces.
            path.move(to: p(12, 2.6))
            path.addLine(to: p(21, 7.4))
            path.addLine(to: p(21, 16.6))
            path.addLine(to: p(12, 21.4))
            path.addLine(to: p(3, 16.6))
            path.addLine(to: p(3, 7.4))
            path.closeSubpath()
            path.move(to: p(3, 7.4)); path.addLine(to: p(12, 12.2)); path.addLine(to: p(21, 7.4))
            path.move(to: p(12, 12.2)); path.addLine(to: p(12, 21.4))

        case .cursor:
            // Pointer arrow over a gear.
            path.move(to: p(4.5, 3.0))
            path.addLine(to: p(4.5, 16.5))
            path.addLine(to: p(8.4, 12.9))
            path.addLine(to: p(11.0, 18.8))
            path.addLine(to: p(13.6, 17.6))
            path.addLine(to: p(11.1, 11.9))
            path.addLine(to: p(16.4, 11.6))
            path.closeSubpath()
            path.addEllipse(in: CGRect(x: 15.0 * s, y: 3.0 * s, width: 6.2 * s, height: 6.2 * s))
            path.addEllipse(in: CGRect(x: 17.3 * s, y: 5.3 * s, width: 1.6 * s, height: 1.6 * s))

        case .chip:
            // Processor outline with pins and a prompt inside.
            path.addRoundedRect(in: CGRect(x: 6.5 * s, y: 6.5 * s, width: 11 * s, height: 11 * s),
                                cornerSize: CGSize(width: 2 * s, height: 2 * s))
            for offset in [9.0, 12.0, 15.0] as [CGFloat] {
                path.move(to: p(offset, 3.0)); path.addLine(to: p(offset, 6.5))
                path.move(to: p(offset, 17.5)); path.addLine(to: p(offset, 21.0))
                path.move(to: p(3.0, offset)); path.addLine(to: p(6.5, offset))
                path.move(to: p(17.5, offset)); path.addLine(to: p(21.0, offset))
            }
            path.move(to: p(9.4, 10.6)); path.addLine(to: p(11.2, 12.0)); path.addLine(to: p(9.4, 13.4))
            path.move(to: p(12.6, 14.6)); path.addLine(to: p(15.0, 14.6))

        case .bag:
            path.addRoundedRect(in: CGRect(x: 4.5 * s, y: 7.0 * s, width: 15 * s, height: 14 * s),
                                cornerSize: CGSize(width: 2.4 * s, height: 2.4 * s))
            path.move(to: p(8.5, 7.0))
            path.addQuadCurve(to: p(15.5, 7.0), control: p(12, 1.4))
            path.move(to: p(12, 10.5)); path.addLine(to: p(12, 15.0))
            path.move(to: p(9.6, 12.6)); path.addLine(to: p(12, 15.0)); path.addLine(to: p(14.4, 12.6))

        case .terminal:
            path.addRoundedRect(in: CGRect(x: 2.5 * s, y: 4.0 * s, width: 19 * s, height: 16 * s),
                                cornerSize: CGSize(width: 2.6 * s, height: 2.6 * s))
            path.move(to: p(6.5, 9.5)); path.addLine(to: p(9.0, 12.0)); path.addLine(to: p(6.5, 14.5))
            path.move(to: p(11.5, 15.0)); path.addLine(to: p(16.5, 15.0))

        case .layers:
            // Two stacked frames: the Side by Side view.
            path.addRoundedRect(in: CGRect(x: 3.0 * s, y: 3.0 * s, width: 13 * s, height: 13 * s),
                                cornerSize: CGSize(width: 2.4 * s, height: 2.4 * s))
            path.addRoundedRect(in: CGRect(x: 8.0 * s, y: 8.0 * s, width: 13 * s, height: 13 * s),
                                cornerSize: CGSize(width: 2.4 * s, height: 2.4 * s))

        case .gear:
            // Gear: eight teeth on a ring with a hole in the middle.
            path.addEllipse(in: CGRect(x: 8.6 * s, y: 8.6 * s, width: 6.8 * s, height: 6.8 * s))
            let centre = CGPoint(x: 12 * s, y: 12 * s)
            for index in 0..<8 {
                let angle = Double(index) * Double.pi / 4.0
                let inner = 7.2 * s
                let outer = 10.6 * s
                let halfWidth = 1.15 * s
                let x1 = centre.x + CGFloat(cos(angle)) * inner - CGFloat(sin(angle)) * halfWidth
                let y1 = centre.y + CGFloat(sin(angle)) * inner + CGFloat(cos(angle)) * halfWidth
                let x2 = centre.x + CGFloat(cos(angle)) * outer - CGFloat(sin(angle)) * halfWidth
                let y2 = centre.y + CGFloat(sin(angle)) * outer + CGFloat(cos(angle)) * halfWidth
                let x3 = centre.x + CGFloat(cos(angle)) * outer + CGFloat(sin(angle)) * halfWidth
                let y3 = centre.y + CGFloat(sin(angle)) * outer - CGFloat(cos(angle)) * halfWidth
                let x4 = centre.x + CGFloat(cos(angle)) * inner + CGFloat(sin(angle)) * halfWidth
                let y4 = centre.y + CGFloat(sin(angle)) * inner - CGFloat(cos(angle)) * halfWidth
                path.move(to: CGPoint(x: x1, y: y1))
                path.addLine(to: CGPoint(x: x2, y: y2))
                path.addLine(to: CGPoint(x: x3, y: y3))
                path.addLine(to: CGPoint(x: x4, y: y4))
                path.closeSubpath()
            }

        case .screen:
            path.addRoundedRect(in: CGRect(x: 2.5 * s, y: 3.5 * s, width: 19 * s, height: 13 * s),
                                cornerSize: CGSize(width: 2.4 * s, height: 2.4 * s))
            path.move(to: p(9.0, 20.5)); path.addLine(to: p(15.0, 20.5))
            path.move(to: p(12.0, 16.5)); path.addLine(to: p(12.0, 20.5))
        }
        return path
    }
}

struct VectorIconView: View {
    let icon: VectorIcon
    var lineWidth: CGFloat = 1.6

    var body: some View {
        GeometryReader { geometry in
            icon.path(in: geometry.size)
                .stroke(style: StrokeStyle(lineWidth: lineWidth, lineCap: .round, lineJoin: .round))
        }
        .aspectRatio(1, contentMode: .fit)
    }
}
