import SwiftUI

extension View {
  /// Takes the room there is and never asks for more than this. Without a least size of its
  /// own a pane reports the one of its content, measured at no width at all, where a sentence
  /// is as tall as it has letters, and the window grows past the screen to give it that.
  func paneFloor(width: CGFloat = 0, height: CGFloat = 0, alignment: Alignment = .topLeading)
    -> some View
  {
    frame(
      minWidth: width, maxWidth: .infinity, minHeight: height, maxHeight: .infinity,
      alignment: alignment
    )
    .clipped()
  }

  /// As high as its content, up to `most`. The rest is reached by scrolling.
  func scrolls(past most: CGFloat) -> some View {
    ScrollView { self }
      .scrollBounceBehavior(.basedOnSize)
      .frame(maxHeight: most)
      .fixedSize(horizontal: false, vertical: true)
  }
}
