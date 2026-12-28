import SwiftUI

/// A git branch, as git tools draw it: SF Symbols has only arrows for one.
/// It takes the colour of the text beside it.
struct BranchMark: View {
    var size: CGFloat = 11

    var body: some View {
        Shape().stroke(style: StrokeStyle(lineWidth: size / 10, lineCap: .round)).frame(width: size, height: size).accessibilityHidden(true)
    }

    private struct Shape: SwiftUI.Shape {
        func path(in rect: CGRect) -> Path {
            // On a grid of 20: a trunk between two commits, and one that left it.
            let unit = min(rect.width, rect.height) / 20, r: CGFloat = 2.6
            return Path { path in
                for (x, y) in [(5.0, 3.6), (5.0, 16.4), (15.0, 3.6)] {
                    path.addEllipse(in: CGRect(x: x - r, y: y - r, width: 2 * r, height: 2 * r))
                }
                path.move(to: CGPoint(x: 5, y: 3.6 + r)); path.addLine(to: CGPoint(x: 5, y: 16.4 - r))
                path.move(to: CGPoint(x: 15, y: 3.6 + r))
                path.addLine(to: CGPoint(x: 15, y: 7.2))
                path.addQuadCurve(to: CGPoint(x: 12, y: 10.2), control: CGPoint(x: 15, y: 10.2))
                path.addLine(to: CGPoint(x: 5, y: 10.2))
            }.applying(CGAffineTransform(scaleX: unit, y: unit).concatenating(CGAffineTransform(translationX: rect.minX, y: rect.minY)))
        }
    }
}
