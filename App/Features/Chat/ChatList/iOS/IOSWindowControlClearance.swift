#if os(iOS)
    import SwiftUI
    import UIKit

    // SwiftUI's safe area does not expose iPad window-control clearance for a
    // custom header. Read UIKit's corner-adapted margins without hosting controls.
    @available(iOS 26, *)
    struct IOSWindowControlClearance: UIViewRepresentable {
        let onChange: (CGFloat, CGFloat) -> Void

        func makeUIView(context: Context) -> Probe { Probe(onChange: onChange) }
        func updateUIView(_ view: Probe, context: Context) { view.onChange = onChange }

        final class Probe: UIView {
            var onChange: (CGFloat, CGFloat) -> Void
            private var reported: (CGFloat, CGFloat)?

            init(onChange: @escaping (CGFloat, CGFloat) -> Void) {
                self.onChange = onChange
                super.init(frame: .zero)
                isUserInteractionEnabled = false
                let marker = UIView()
                marker.translatesAutoresizingMaskIntoConstraints = false
                addSubview(marker)
                let guide = layoutGuide(for: .margins(cornerAdaptation: .horizontal))
                NSLayoutConstraint.activate([
                    marker.leftAnchor.constraint(equalTo: guide.leftAnchor),
                    marker.rightAnchor.constraint(equalTo: guide.rightAnchor),
                    marker.topAnchor.constraint(equalTo: topAnchor),
                    marker.heightAnchor.constraint(equalToConstant: 0),
                ])
            }

            required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

            override func layoutSubviews() {
                super.layoutSubviews()
                guard window != nil, bounds.width > 0 else { return }
                let adapted = layoutGuide(for: .margins(cornerAdaptation: .horizontal)).layoutFrame
                let standard = layoutGuide(for: .margins()).layoutFrame
                let left = adapted.minX > standard.minX ? adapted.minX - bounds.minX : 0
                let right = adapted.maxX < standard.maxX ? bounds.maxX - adapted.maxX : 0
                guard reported.map({ $0 != (left, right) }) ?? true else { return }
                reported = (left, right)
                DispatchQueue.main.async { [weak self] in
                    guard let self, window != nil, reported.map({ $0 == (left, right) }) == true
                    else { return }
                    onChange(left, right)
                }
            }
        }
    }
#endif
