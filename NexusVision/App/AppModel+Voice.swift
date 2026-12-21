//
//  AppModel+Voice.swift
//  Nexus Vision v0.5 — voix
//
//  Branchements de l'assistant vocal et du micro partagé sur l'app, avec l'API interne d'AppModel seulement
//  (aucun membre privé ici). Appelé une fois depuis `AppModel.init` (`connectVoice()`, marqué « v0.5 voix »).
//

import Foundation
import CoreGraphics
import NexusCore

extension AppModel {

    /// Relie sous-titres, correction Whisper, dictée et assistant vocal.
    func connectVoice() {
        let voice = voiceAssistant

        // Sous-titres : correction Whisper (si installée et activée) ; l'assistant écoute à travers eux
        // quand ils tournent ; sa propre voix n'y apparaît pas.
        captions.refiner = SpeechModelManager.shared
        captions.onRecognizedSpeech = { [weak voice] result in
            voice?.handleRecognized(result, fromCaptions: true)
        }
        captions.isOwnVoice = { [weak voice] text in
            voice?.isOwnVoice(text) ?? false
        }
        voice.captions = captions

        // Contexte borné de la question (jamais l'image : elle est passée à part).
        voice.contextProvider = { [weak self] in
            self?.voiceSceneContext() ?? .empty
        }
        // Lecture du texte de toute l'image (même chemin que « Lire le texte »).
        voice.textReader = { [weak self] completion in
            guard let self, let source = self.answers.textSource else {
                completion(nil)
                return
            }
            source(nil) { reading in
                completion(reading.isEmpty || reading.failure != nil ? nil : reading.text)
            }
        }
        voice.engineProvider = { [weak self] in
            self?.answers.assistantEngine
        }
        voice.isWakeSuppressed = { [weak self] in
            self?.answers.dictation.isListening ?? false
        }

        // Commandes déterministes.
        voice.onCaptions = { [weak self] on in
            guard let self else { return }
            if on {
                self.captions.start()
            } else {
                self.captions.pause(reason: "Coupés à la voix")
            }
        }
        voice.onSelect = { [weak self] target in
            self?.selectForVoice(target)
        }
        voice.onClearSelection = { [weak self] in
            self?.clearSelection()
        }
        voice.onRuleCommand = { [weak self] text in
            guard let self else { return (nil, false) }
            let before = self.transcript.count
            self.send(text)
            let reply = self.transcript.dropFirst(before).last(where: { $0.role == .assistant })?.text
            return (reply, self.speakReplies)
        }
        // v0.5 intégration : navigateur (lot 5), coquille système (lot 6), clavier (lot 5).
        voice.onOpenBrowser = { [weak self] query in
            self?.browser.open(query: query)
        }
        voice.onSystemCommand = { [weak self] text in
            guard let self else { return false }
            if self.system.suggestion != nil, SystemVoiceYes.matches(text) {
                return self.system.perform(.acceptSuggestion)
            }
            return self.system.handleVoiceCommand(text)
        }
        voice.onSpeechHeard = { [weak self] in
            self?.noteSpeechHeard()
        }
        KeyboardShortcuts.shared.onAssistant = { [weak voice] in
            voice?.toggleListening()
        }

        // Écoute dès l'ouverture si l'utilisateur l'a choisi (jamais en démo / CI).
        if !isDemo && !ProcessInfo.processInfo.arguments.contains(CaptionService.demoLaunchArgument) {
            voice.startIfPreferred()
        }
    }

    /// Objets suivis, sélection, objet regardé, fin des sous-titres.
    func voiceSceneContext() -> AssistantSceneContext {
        let objects = sceneObjects.filter { !$0.isPending }
        let names = objects.sorted { $0.confidence > $1.confidence }.map(\.name)
        let selected = sceneObjects.first(where: { $0.isSelected })?.name ?? selection?.name
        var gazed: String?
        if gazeActive, let id = gaze.fixationTarget {
            gazed = sceneObjects.first(where: { $0.id == id })?.name
        }
        let captionsTail: String? = captions.isListening
            ? captions.recentText(maxCharacters: AssistantPromptLimits().maxCaptionsCharacters)
            : nil
        return AssistantSceneContext(objectNames: names,
                                     selectedName: selected,
                                     gazedName: gazed,
                                     captionsTail: captionsTail,
                                     readText: nil,
                                     hasImage: false)
    }

    /// « Sélectionne la tasse » : l'objet repéré dont le nom correspond ; « sélectionne ça » : l'objet regardé,
    /// sinon celui que la main vise. Renvoie le nom sélectionné.
    func selectForVoice(_ target: String?) -> String? {
        guard phase == .running else { return nil }
        let candidates = sceneObjects.filter { !$0.isPending }
        let object: SceneObject?
        if let target {
            let wanted = CaptionText.fold(target)
            object = candidates.first { CaptionText.fold($0.name) == wanted }
                ?? candidates.first {
                    let name = CaptionText.fold($0.name)
                    return name.contains(wanted) || wanted.contains(name)
                }
        } else if gazeActive, let id = gaze.fixationTarget {
            object = candidates.first { $0.id == id }
        } else if let id = hoveredObjectID {
            object = candidates.first { $0.id == id }
        } else {
            object = nil
        }
        guard let object else { return nil }
        selectAt(normalized: object.box.center)
        return object.name
    }
}

// MARK: - v0.5 intégration : voix → coquille système

/// « Oui » qui accepte la suggestion affichée (l'analyseur système ne le reconnaît pas seul).
enum SystemVoiceYes {
    static func matches(_ text: String) -> Bool {
        let t = text.lowercased()
            .replacingOccurrences(of: "’", with: "'")
            .folding(options: .diacriticInsensitive, locale: Locale(identifier: "fr_FR"))
            .trimmingCharacters(in: CharacterSet.punctuationCharacters.union(.whitespacesAndNewlines))
        return ["oui", "ouais", "ok", "okay", "d'accord", "vas-y", "vas y", "volontiers", "oui merci"].contains(t)
    }
}

@MainActor private var speechHeardReset: DispatchWorkItem?

extension AppModel {
    /// Quelqu'un parle : signal booléen pour les suggestions (aucun texte transmis), retombe après 4 s de silence.
    func noteSpeechHeard() {
        system.reportSpeechActivity(true)
        speechHeardReset?.cancel()
        let item = DispatchWorkItem { [weak self] in
            MainActor.assumeIsolated { self?.system.reportSpeechActivity(false) }
        }
        speechHeardReset = item
        DispatchQueue.main.asyncAfter(deadline: .now() + 4, execute: item)
    }
}
