.pragma library

// How reasoning efforts are named in menus (the provider's level ids → words).
function effortName(value) {
    const names = {minimal: qsTr("Minimal"), low: qsTr("Low"), medium: qsTr("Medium"), high: qsTr("High"), xhigh: qsTr("Extra high"), max: qsTr("Max"), ultra: qsTr("Ultra")}
    return names[value] || (value ? value.charAt(0).toUpperCase() + value.slice(1) : "")
}

// The order chats were last used in (typed in, clicked, given something to ask about), shared by every chat: the
// highest is the one a paper sends a selection or figure to (DocumentWorkspace.readerAsked).
var chatUse = 0
function nextChatUse() { return ++chatUse }

// "Explain the code" in the AI answer language (Settings › General); English for "same as paper".
function explainCode(language) {
    const phrases = {ko: "코드 설명해줘", en: "Explain the code", ja: "コードを説明して", zh: "请解释一下代码",
                     de: "Erkläre mir den Code", fr: "Explique-moi le code", es: "Explícame el código"}
    return phrases[language] || phrases.en
}
