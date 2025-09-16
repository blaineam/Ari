//
//  TextOutputFormat.swift
//  Ari
//
//  Created by Blaine Miller on 2/8/25.
//


import Splash
import SwiftUI

struct TextOutputFormat: OutputFormat {
  private let theme: Theme

  init(theme: Theme) {
    self.theme = theme
  }

  func makeBuilder() -> Builder {
    Builder(theme: self.theme)
  }
}

extension TextOutputFormat {
  struct Builder: OutputBuilder {
    private let theme: Theme
    private var attributedString: AttributedString

    fileprivate init(theme: Theme) {
      self.theme = theme
      self.attributedString = AttributedString()
    }

    mutating func addToken(_ token: String, ofType type: TokenType) {
      let color = self.theme.tokenColors[type] ?? self.theme.plainTextColor
      var tokenString = AttributedString(token)
      tokenString.foregroundColor = .init(color)
      self.attributedString.append(tokenString)
    }

    mutating func addPlainText(_ text: String) {
      var textString = AttributedString(text)
      textString.foregroundColor = .init(self.theme.plainTextColor)
      self.attributedString.append(textString)
    }

    mutating func addWhitespace(_ whitespace: String) {
      let whitespaceString = AttributedString(whitespace)
      self.attributedString.append(whitespaceString)
    }

    func build() -> Text {
      return Text(self.attributedString)
    }
  }
}
