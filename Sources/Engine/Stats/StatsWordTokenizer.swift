// Copyright 2026 Adhish Thite
// SPDX-License-Identifier: Apache-2.0

import Foundation
import NaturalLanguage

public enum WordTokenizer {
  private static let countableScalars = CharacterSet.alphanumerics.subtracting(.nonBaseCharacters)
  public static func words(in text: String) -> [String] {
    let tokenizer = NLTokenizer(unit: .word)
    tokenizer.string = text
    return tokenizer.tokens(for: text.startIndex..<text.endIndex).compactMap {
      let word = text[$0]
      return word.unicodeScalars.contains(where: countableScalars.contains) ? String(word) : nil
    }
  }
  public static func count(in text: String) -> Int { words(in: text).count }
}

public enum StatsWordTokenizer {
  static let stopWords = Set(
    """
    a an the and or but if so of to in on at by for with from as is are was were be been being am
    do does did have has had i me my we our us you your he him his she her it its they them their
    this that these those there here what which who whom when where why how not no yes can could
    will would should shall may might must just also than then too very up down out into about
    over again all any some more most other such only own same because while before after okay ok
    um uh yeah don't doesn't didn't can't won't isn't aren't wasn't i'm i've i'll i'd it's that's
    there's we're we've we'll you're you've you'll they're they've he's she's और है हैं का की के
    को में से पर यह वह ये वो हम तुम आप मैं एक हो था थी थे ही भी तो ना नहीं आणि आहे आहेत ला चा ची
    चे मध्ये मी तू ती ते हा हे नाही पण किंवा
    """.split(whereSeparator: \.isWhitespace).map(String.init))
  private static let edgePunctuation = CharacterSet.alphanumerics.union(.nonBaseCharacters).inverted
  static let maximumScalars = 48
  public static func words(in text: String) -> [String] {
    WordTokenizer.words(in: text).compactMap(normalize)
  }
  static func normalize(_ token: String) -> String? {
    let word = token.lowercased().replacingOccurrences(of: "\u{2019}", with: "'")
      .trimmingCharacters(in: edgePunctuation)
    let length = word.unicodeScalars.count
    guard length >= 2, length <= maximumScalars,
      word.unicodeScalars.contains(where: CharacterSet.letters.contains),
      !stopWords.contains(word)
    else { return nil }
    return word
  }
}
