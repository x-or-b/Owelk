import QtQuick
import QtQuick.Controls
import QtQuick.Layouts
import Owelk.Ui
import "AiNames.js" as AiNames

// The AI provider and its models, Gloss, and how answers are written.
ColumnLayout {
    id: root
    objectName: "aiSettings"
    spacing: 22
    readonly property var ai: researchStore.ai
    readonly property var current: ai.providers.find(function(p) { return p.id === ai.provider }) || ({})
    readonly property bool needsKey: current.kind === "api"
    readonly property bool keyStored: (ai.providers, ai.hasApiKey(current.id))
    property string testResult: ""
    property bool testOk: false
    property var codexAccount: ({})
    property var chatGptAccount: ai.chatGptAccount()
    // The provider's models, as the AI panel offers them: [{id, name, efforts, defaultEffort}].
    property var models: []
    property bool modelsLoaded: false
    property bool otherModel: false
    readonly property string chatModel: (ai.providers, current.model || "")
    readonly property var chatInfo: models.find(function(m) { return m.id === root.chatModel }) || ({})
    readonly property string glossChoice: (ai.providers, ai.glossChoice(currentId))
    readonly property string glossEffort: (ai.providers, ai.glossEffort(currentId))
    readonly property var glossInfo: models.find(function(m) { return m.id === (root.glossChoice === "auto" ? root.ai.glossModel(root.currentId) : root.glossChoice) }) || ({})
    property int settingsRevision: 0
    Connections {
        target: root.ai
        function onConnectionTested(provider, ok, detail) { root.testOk = ok; root.testResult = detail }
        function onCodexAccountChanged(account) { root.codexAccount = account }
        function onChatGptAccountChanged(account) { root.chatGptAccount = account }
        function onModelsLoaded(provider, list) {
            if (provider !== root.currentId) return
            root.models = list; root.modelsLoaded = true
        }
    }
    Connections { target: researchStore; function onSettingsChanged() { root.settingsRevision++ } }
    // A box whose list may change shows the choice (at) again after it does: a new list puts a ComboBox on its first
    // entry, over a binding of currentIndex.
    component ChoiceBox: ComboBox {
        property int at: 0
        function sync() { currentIndex = at }
        onAtChanged: Qt.callLater(sync)
        onModelChanged: Qt.callLater(sync)
        Component.onCompleted: sync()
    }
    // Re-read the account and the models when the provider changes, not when its details refresh.
    readonly property string currentId: current.id || ""
    onCurrentIdChanged: refreshProvider()
    function refreshProvider() {
        testResult = ""
        models = []; modelsLoaded = false; otherModel = false
        if (currentId === "codex") ai.refreshCodexAccount()
        if (currentId.length) ai.listModels(currentId)
    }
    Component.onCompleted: refreshProvider()
    SettingsGroup {
        objectName: "providerGroup"
        title: qsTr("Provider")
        note: qsTr("Keys are stored in %1.").arg(root.ai.keyStorage()) + " " + qsTr("Before the first request to a provider, Owelk shows what will be sent.") + " "
            + qsTr("Claude is available with an API key; signing in with a Claude.ai account is not offered because Anthropic does not allow it for third-party apps.")
        SettingsRow {
            objectName: "settingsRow-provider"
            label: qsTr("Provider")
            ChoiceBox {
                objectName: "aiSettingsProvider"
                Layout.preferredWidth: 220
                textRole: "name"
                model: root.ai.providers
                at: Math.max(0, root.ai.providers.findIndex(function(p) { return p.id === root.ai.provider }))
                onActivated: function(index) { root.ai.provider = root.ai.providers[index].id }
            }
        }
        SettingsRow {
            visible: root.needsKey
            objectName: "settingsRow-apiKey"
            label: qsTr("API key")
            wide: true
            TextField {
                id: keyField
                objectName: "aiKeyField"
                Layout.fillWidth: true
                echoMode: TextInput.Password
                placeholderText: root.keyStored ? qsTr("Stored securely") : qsTr("Paste your API key")
                onAccepted: if (text.trim().length && root.ai.setApiKey(root.current.id, text)) clear()
            }
            Button {
                objectName: "aiSaveKey"; text: qsTr("Save"); primary: keyField.text.trim().length > 0
                enabled: keyField.text.trim().length > 0
                onClicked: { if (root.ai.setApiKey(root.current.id, keyField.text)) keyField.clear() }
            }
            IconButton { objectName: "aiRemoveKey"; visible: root.keyStored; icon.name: "trash"; tint: Theme.danger; description: qsTr("Remove the stored key"); onClicked: { keyConfirm.provider = root.current.id; keyConfirm.open() } }
            IconButton {
                objectName: "aiGetKey"
                visible: !root.keyStored && (root.current.id === "claude" || root.current.id === "openai")
                icon.name: "external"; description: qsTr("Get a key…")
                onClicked: Qt.openUrlExternally(root.current.id === "claude" ? "https://console.anthropic.com/settings/keys" : "https://platform.openai.com/api-keys")
            }
        }
        SettingsRow {
            visible: root.current.id === "codex"
            objectName: "settingsRow-account"
            label: qsTr("Account")
            detail: root.codexAccount.available === false ? qsTr("Codex CLI not found — install it to sign in")
                : root.codexAccount.signedIn ? qsTr("Signed in") + (root.codexAccount.email ? qsTr(" as ") + root.codexAccount.email : "") : qsTr("Not signed in")
            Button {
                objectName: "codexSignIn"
                text: root.codexAccount.signedIn ? qsTr("Sign Out") : qsTr("Sign in with ChatGPT")
                enabled: root.codexAccount.available !== false
                onClicked: root.codexAccount.signedIn ? root.ai.codexSignOut() : root.ai.codexSignIn()
            }
        }
        // Sign in with ChatGPT: the browser signs in at OpenAI, and answers use the reader's ChatGPT plan.
        SettingsRow {
            visible: root.current.id === "chatgpt"
            objectName: "settingsRow-chatGptAccount"
            label: qsTr("Account")
            detail: root.chatGptAccount.pending ? qsTr("Finish signing in in the browser")
                : root.chatGptAccount.signedIn ? (root.chatGptAccount.email ? qsTr("%1 · answers use your ChatGPT plan").arg(root.chatGptAccount.email)
                                                                          : qsTr("Answers use your ChatGPT plan"))
                : root.chatGptAccount.registered ? qsTr("Signed in without permission to use your ChatGPT plan")
                : root.chatGptAccount.error ? root.chatGptAccount.error + " " + qsTr("A work or school account may need ChatGPT account (Codex).")
                : qsTr("Not signed in")
            Button {
                objectName: "chatGptSignIn"
                text: root.chatGptAccount.registered ? qsTr("Sign Out") : qsTr("Continue with ChatGPT")
                primary: !root.chatGptAccount.registered
                onClicked: root.chatGptAccount.registered ? root.ai.chatGptSignOut() : root.ai.chatGptSignIn()
            }
            IconButton {
                objectName: "chatGptUsage"
                visible: root.chatGptAccount.registered
                icon.name: "external"; description: qsTr("Manage usage")
                onClicked: Qt.openUrlExternally("https://chatgpt.com/settings/usage")
            }
        }
        SettingsRow {
            visible: root.current.id === "ollama"
            objectName: "settingsRow-host"
            label: qsTr("Host")
            wide: true
            TextField {
                Layout.fillWidth: true
                text: researchStore.setting("ai.baseUrl.ollama", "http://127.0.0.1:11434/")
                onEditingFinished: { researchStore.setSetting("ai.baseUrl.ollama", text.trim()); root.ai.listModels("ollama") }
            }
        }
        // The model and reasoning effort the AI panel starts with (the same choice as its model menu).
        SettingsRow {
            objectName: "settingsRow-model"
            label: qsTr("Model")
            ChoiceBox {
                id: modelBox
                objectName: "aiModelBox"
                Layout.preferredWidth: 220
                readonly property int found: root.models.findIndex(function(m) { return m.id === root.chatModel })
                readonly property var names: (root.models.length ? root.models.map(function(m) { return m.name }) : [root.modelsLoaded ? qsTr("Default model") : qsTr("Loading…")]).concat([qsTr("Other…")])
                // A model typed by name (not in the list) shows as Other….
                readonly property bool custom: root.otherModel || (root.models.length > 0 && found < 0 && root.chatModel.length > 0)
                model: names
                at: custom ? names.length - 1 : Math.max(0, found)
                onActivated: function(index) {
                    root.otherModel = index === names.length - 1
                    if (root.otherModel) { modelField.forceActiveFocus(); return }
                    root.ai.setModel(root.currentId, root.models.length ? root.models[index].id : "")
                }
            }
        }
        SettingsRow {
            visible: modelBox.custom
            objectName: "settingsRow-modelName"
            label: qsTr("Model name")
            wide: true
            TextField {
                id: modelField
                objectName: "aiModelField"
                Layout.fillWidth: true
                text: root.chatModel
                placeholderText: root.current.defaultModel || qsTr("Model name")
                onEditingFinished: root.ai.setModel(root.currentId, text.trim())
            }
        }
        SettingsRow {
            visible: (root.chatInfo.efforts || []).length > 0
            objectName: "settingsRow-reasoning"
            label: qsTr("Reasoning")
            detail: qsTr("Higher thinks longer and costs more")
            ChoiceBox {
                objectName: "aiEffortBox"
                Layout.preferredWidth: 160
                readonly property var efforts: root.chatInfo.efforts || []
                readonly property string chosen: (root.settingsRevision, researchStore.setting("ai.effort." + root.currentId, ""))
                model: efforts.map(function(e) { return AiNames.effortName(e) })
                at: Math.max(0, efforts.indexOf(efforts.indexOf(chosen) >= 0 ? chosen : (root.chatInfo.defaultEffort || efforts[0])))
                onActivated: function(index) { researchStore.setSetting("ai.effort." + root.currentId, efforts[index]) }
            }
        }
        SettingsRow {
            objectName: "settingsRow-connection"
            label: qsTr("Connection")
            detail: root.testResult
            Icon { visible: root.testResult.length > 0 && root.testResult !== "Testing…"; name: root.testOk ? "ok" : "alert"; color: root.testOk ? Theme.accent : Theme.danger }
            Label { objectName: "aiTestResult"; visible: false; text: root.testResult }
            Button { objectName: "aiTestConnection"; text: qsTr("Test"); onClicked: { root.testOk = false; root.testResult = qsTr("Testing…"); root.ai.testConnection(root.current.id) } }
        }
    }
    // Gloss (a word's meaning or a passage's translation beside the selection): quick by default.
    SettingsGroup {
        objectName: "settingsGroup-gloss"
        title: qsTr("Gloss")
        note: qsTr("A word's meaning or a passage's translation beside the selection, with this provider.")
        SettingsRow {
            objectName: "settingsRow-glossModel"
            label: qsTr("Model")
            ChoiceBox {
                objectName: "aiGlossModelBox"
                Layout.preferredWidth: 220
                model: [qsTr("Fast (automatic)")].concat(root.models.map(function(m) { return m.name }))
                at: root.glossChoice === "auto" ? 0 : root.models.findIndex(function(m) { return m.id === root.glossChoice }) + 1
                onActivated: function(index) { root.ai.setGloss(root.currentId, index === 0 ? "" : root.models[index - 1].id, root.glossEffort) }
            }
        }
        SettingsRow {
            visible: (root.glossInfo.efforts || []).length > 0
            objectName: "settingsRow-glossReasoning"
            label: qsTr("Reasoning")
            ChoiceBox {
                objectName: "aiGlossEffortBox"
                Layout.preferredWidth: 160
                readonly property var efforts: root.glossInfo.efforts || []
                model: efforts.map(function(e) { return AiNames.effortName(e) })
                at: Math.max(0, efforts.indexOf(root.glossEffort))
                onActivated: function(index) { root.ai.setGloss(root.currentId, root.glossChoice === "auto" ? "" : root.glossChoice, efforts[index]) }
            }
        }
    }
    SettingsGroup {
        objectName: "settingsGroup-answers"
        title: qsTr("Answers")
        SettingsRow {
            objectName: "settingsRow-explanations"
            label: qsTr("Explanations")
            detail: qsTr("How every answer is written")
            ComboBox {
                objectName: "aiExplainLevelBox"
                Layout.preferredWidth: 200
                model: [qsTr("Easy, with examples"), qsTr("Brief")]
                currentIndex: researchStore.setting("ai.explainLevel", "easy") === "brief" ? 1 : 0
                onActivated: function(index) { researchStore.setSetting("ai.explainLevel", index === 1 ? "brief" : "easy") }
            }
        }
        // Reading Guide: about one mark a page with explaining comments, or a few marks with short ones (AiContext).
        SettingsRow {
            objectName: "settingsRow-readingGuide"
            label: qsTr("Reading guide")
            detail: qsTr("How many marks it proposes for a paper, and how much their comments explain")
            ComboBox {
                objectName: "aiGuideModeBox"
                Layout.preferredWidth: 200
                model: [qsTr("Detailed, about one a page"), qsTr("Concise, the essentials")]
                currentIndex: researchStore.setting("ai.guideMode", "detailed") === "concise" ? 1 : 0
                onActivated: function(index) { researchStore.setSetting("ai.guideMode", index === 1 ? "concise" : "detailed") }
            }
        }
        SettingsRow {
            objectName: "settingsRow-instructions"
            label: qsTr("Instructions")
            detail: qsTr("Added to every question, for example: \"Put English terms in brackets\" or \"I know Kalman filters\"")
            wide: true
            TextArea {
                objectName: "aiInstructions"
                Layout.fillWidth: true
                Layout.preferredHeight: Math.max(60, implicitHeight)
                wrapMode: TextEdit.Wrap
                placeholderText: qsTr("Optional")
                text: researchStore.setting("ai.instructions")
                onEditingFinished: researchStore.setSetting("ai.instructions", text.trim().slice(0, 2000))
            }
        }
        SettingsRow {
            objectName: "settingsRow-followUps"
            label: qsTr("Suggest next questions")
            detail: qsTr("Two or three questions under the last answer; a click asks one")
            Switch {
                objectName: "aiFollowUpsSwitch"
                checked: researchStore.setting("ai.followUps", "1") === "1"
                onToggled: researchStore.setSetting("ai.followUps", checked ? "1" : "0")
            }
        }
        SettingsRow {
            objectName: "settingsRow-showThinking"
            label: qsTr("Show thinking")
            detail: qsTr("A short summary of the model's reasoning, folded above each answer")
            Switch {
                objectName: "aiShowThinking"
                checked: researchStore.setting("ai.showThinking", "1") === "1"
                onToggled: researchStore.setSetting("ai.showThinking", checked ? "1" : "0")
            }
        }
    }
    ConfirmDialog {
        id: keyConfirm
        objectName: "aiKeyConfirm"
        property string provider: ""
        title: qsTr("Remove the stored key?")
        message: qsTr("Owelk forgets the key on this computer. The key itself still works; paste it again to use it.")
        actionText: qsTr("Remove")
        onConfirmed: root.ai.clearApiKey(provider)
    }
}
