import Testing
@testable import BarkCore

@Test func dictionaryMatchesWholeWordsAndPunctuationEntries() {
    let rules = DictionaryMatcher.parse("""
    # comments are ignored
    tail scale => Tailscale
    u. i. s => UIs
    u. i. => UI
    s.s. h => SSH
    c++ => C++
    """)
    let compiled = DictionaryMatcher.compile(rules)

    #expect(DictionaryMatcher.apply("connect via tail scale over s.s. h", compiled: compiled) == "connect via Tailscale over SSH")
    #expect(DictionaryMatcher.apply("build custom u. i. s and a clean u. i. in c++", compiled: compiled) == "build custom UIs and a clean UI in C++")
    // Must not match inside larger words
    #expect(DictionaryMatcher.apply("detail scales nicely", compiled: compiled) == "detail scales nicely")
}

@Test func dictionaryLongestMatchWinsOverShorterPrefix() {
    let rules = DictionaryMatcher.parse("""
    t three => T3
    t three code => T3 Code
    """)
    #expect(DictionaryMatcher.apply("open t three code and t three", rules: rules) == "open T3 Code and T3")
}

@Test func dictionaryPreservesProperCasingAfterAllCapsNormalization() {
    let rules = DictionaryMatcher.parse("""
    anti-gravity => Antigravity
    t three code => T3 Code
    u i => UI
    """)
    let raw = "I DON'T KNOW HOW MUCH USAGE I HAVE THROUGH ANTI-GRAVITY IN T THREE CODE U I."
    let normalized = DictationFormatter.normalizeAllCaps(raw)
    let formatted = DictationFormatter.format(DictionaryMatcher.apply(normalized, rules: rules))
    #expect(formatted == "I don't know how much usage I have through Antigravity in T3 Code UI.")
}
