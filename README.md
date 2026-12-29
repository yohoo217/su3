# su3

[繁體中文](#繁體中文) · [English](#english)

## 繁體中文

你有沒有打了很長一串才發現忘了切換中英文的經驗？我想讓中文和英文能自然接在一起，因此以 [McBopomofo 小麥注音](https://github.com/openvanilla/McBopomofo) 為基礎，開發 macOS 注音輸入法 su3。

目前支援中英混打、英文與中文句子建議、Tab 接受建議，以及依手動選字記錄調整候選順序。Apple Intelligence 建議需要支援的 Mac 與已啟用的系統模型。

![TextEdit 中英混排示例](docs/images/textedit-example.png)

上圖為 TextEdit 中英混排文字示例。

### 建置與試用

使用 Xcode 開啟 `McBopomofo.xcodeproj`，選擇 `McBopomofo` scheme 建置。此版本仍在開發測試中，歡迎回報混打、候選字與切換問題。

授權條款見 [LICENSE.txt](LICENSE.txt)。原版說明見 [README.markdown](README.markdown)。

## English

Have you ever typed a long passage before realizing your input language was wrong? su3 is a macOS Zhuyin input method based on [McBopomofo](https://github.com/openvanilla/McBopomofo), designed to make switching between Traditional Chinese and English feel more natural.

It supports mixed typing, sentence suggestions, Tab acceptance and candidate ordering based on your manual selections. Apple Intelligence suggestions require a supported Mac with the system model enabled.

![Mixed Chinese and English text in TextEdit](docs/images/textedit-example.png)

The image shows a sample of mixed text in TextEdit.

### Build and try

Open `McBopomofo.xcodeproj` in Xcode and build the `McBopomofo` scheme. This is a development preview. Feedback on typing, candidates and switching is welcome.

See [LICENSE.txt](LICENSE.txt) for the MIT license and [README.markdown](README.markdown) for upstream documentation.
