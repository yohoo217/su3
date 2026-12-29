import Foundation

// A deliberately conservative first experiment: report ambiguity instead of
// consuming keystrokes. This is not yet connected to InputMethodKit.
let words: Set<String> = ["deploy", "production", "review", "code", "mac", "swift", "api"]
let zhuyinKeys = Set("1qaz2wsxedcrfv5tgbyhnujm8ik,9ol.0p;/-3467 ")
func classify(_ input: String) -> String {
    let lower = input.lowercased()
    let english = words.contains(lower)
    let possibleZhuyin = !lower.isEmpty && lower.allSatisfy { zhuyinKeys.contains($0) }
    if english && possibleZhuyin { return "英文詞／可能是注音按鍵，需選擇" }
    if english { return "英文詞" }
    if possibleZhuyin { return "可能是注音按鍵，交給小麥引擎判斷" }
    return "未識別，保留原始輸入"
}
if CommandLine.arguments.contains("--test") {
    assert(classify("deploy").contains("英文詞"))
    assert(classify("su3").contains("注音"))
    assert(classify("xyz!") == "未識別，保留原始輸入")
    assert(classify("") == "未識別，保留原始輸入")
    print("su3 判斷原型：4 項檢查通過")
} else {
    print("su3 判斷原型：輸入一段按鍵，按 Ctrl+D 結束")
    while let line = readLine() { print("\(line) → \(classify(line))") }
}
