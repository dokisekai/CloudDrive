//
//  IgnoreSettingsView.swift
//  CloudDrive
//
//  Copyright (c) 2026 李彦军
//  https://github.com/dokisekai/CloudDrive
//
//  全局与加密库专属忽略规则设置面板（开发者预设、自定义规则、内置规则查看、加密库.clouddriveignore）
//

import SwiftUI
import CloudDriveCore
import CloudDriveSupport

struct IgnoreSettingsView: View {
    @EnvironmentObject private var appState: AppState
    @ObservedObject private var localization = LocalizationManager.shared
    
    // 0: 全局规则, 1: 加密库专属规则
    @State private var selectedScope: Int = 0
    
    // 全局规则状态
    @State private var globalPatterns: [String] = []
    @State private var newPattern: String = ""
    @State private var enableBuiltinRules: Bool = true
    @State private var showingPresetSheet: Bool = false
    
    // 加密库专属规则状态
    @State private var selectedVaultId: String = ""
    @State private var vaultIgnoreText: String = ""
    @State private var showVaultSavedToast: Bool = false
    // DEF-113：库专属规则保存失败提示（applyLocalRulesEdit throws 透传后 catch 设置）
    @State private var vaultSaveErrorMessage: String?
    
    var body: some View {
        CDSettingsScroll {
            CDSettingsSection {
                HStack {
                    Text(L("ui.rule_scope.77b451a807"))
                    Spacer()
                    CDSettingsChoice(label: L("ui.rule_scope.77b451a807"), selection: $selectedScope,
                                     options: [0, 1], title: { $0 == 0 ? L("ui.global.c9e7983737") : L("ui.per_library.6b8696f7af") })
                }
            } header: { EmptyView() } footer: {
                Text(L("ui.matching_files_stay_local_and_are_not_uploaded.12111296d8"))
            }

            if selectedScope == 0 {
                globalRulesSection
                builtinRulesSection
            } else {
                libraryRulesSection
            }
        }
        .onAppear {
            loadSettings()
            if selectedVaultId.isEmpty, let first = appState.vaults.first {
                selectedVaultId = first.id
                loadVaultRules(vaultId: first.id)
            }
        }
        .sheet(isPresented: $showingPresetSheet) {
            DeveloperPresetSheet(currentPatterns: $globalPatterns, onApplied: {
                saveSettings()
            })
        }
    }
    
    private var globalRulesSection: some View {
        CDSettingsSection(L("ui.custom_rules.f9bcd8d09e")) {
            HStack(spacing: 8) {
                Text(L("ui.arg_rules.62300d83b5", "\(globalPatterns.count)"))
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Spacer()
                Button {
                    showingPresetSheet = true
                } label: {
                    Label(L("ui.import_presets.ca6aa8adfd"), systemImage: "square.and.arrow.down")
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
            }
            HStack(spacing: 8) {
                TextField(L("ui.add_a_rule_e_g_tmp.bba866c5c5"), text: $newPattern)
                    .textFieldStyle(.roundedBorder)
                    .font(.system(.callout, design: .monospaced))
                    .onSubmit { addPattern() }
                Button { addPattern() } label: {
                    Label(L("ignore_btn_add"), systemImage: "plus")
                }
                .buttonStyle(.bordered)
                .disabled(newPattern.trimmingCharacters(in: .whitespaces).isEmpty)
            }

            if globalPatterns.isEmpty {
                Text(L("ignore_empty_custom"))
                    .font(.caption)
                    .foregroundStyle(.secondary)
            } else {
                ForEach(globalPatterns, id: \.self) { pattern in
                    HStack(spacing: 8) {
                        Image(systemName: "line.3.horizontal")
                            .foregroundStyle(.tertiary)
                            .font(.caption)
                        Text(pattern)
                            .font(.system(.callout, design: .monospaced))
                            .lineLimit(1)
                            .truncationMode(.middle)
                            .help(pattern)
                        Spacer()
                        Button { removePattern(pattern) } label: {
                            Image(systemName: "minus.circle")
                                .foregroundStyle(.secondary)
                        }
                        .buttonStyle(.plain)
                        .help(L("ui.remove_rule.525537857d"))
                        .accessibilityLabel(L("ui.remove_rule.525537857d") + " " + pattern)
                    }
                    .padding(.vertical, 1)
                }
            }
        } footer: {
            Text(L("ui.uses_gitignore_syntax_e_g_node_modules_log_keep_log.c871c4ab56"))
        }
    }

    private var builtinRulesSection: some View {
        CDSettingsSection(L("ui.built_in_protections.f0d55aa70d")) {
            Toggle(L("ui.ignore_common_temporary_files.f25a4afa8f"), isOn: $enableBuiltinRules)
                .onChange(of: enableBuiltinRules) { value in
                    IgnoreRuleEngine.shared.enableBuiltinRules = value
                    saveSettings()
                }
            DisclosureGroup(L("ui.view_built_in_rules_arg.54902cd491", "\(IgnoreRuleEngine.builtinRules.count)")) {
                VStack(alignment: .leading, spacing: 8) {
                    ForEach(IgnoreRuleEngine.builtinRules) { rule in
                        HStack {
                            Text(rule.pattern)
                                .font(.system(.caption, design: .monospaced))
                            Spacer()
                            Text(localizedBuiltinRuleComment(rule.pattern, fallback: rule.comment ?? ""))
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }
                }
                .padding(.top, 8)
            }
        } footer: {
            Text(L("ui.system_metadata_and_legacy_thumbnail_catalogs_always.7772c727f9"))
        }
    }

    private var libraryRulesSection: some View {
        CDSettingsSection(L("ui.per_library_rules.70764cbc2d")) {
            if appState.vaults.isEmpty {
                Text(L("ignore_vault_none"))
                    .font(.caption)
                    .foregroundStyle(.secondary)
            } else {
                HStack {
                    Text(L("ui.choose_library.218fedbe35"))
                    Spacer()
                    CDSettingsChoice(label: L("ui.choose_library.218fedbe35"), selection: $selectedVaultId,
                                     options: appState.vaults.map(\.id),
                                     title: { id in appState.vaults.first(where: { $0.id == id })?.name ?? L("ui.not_selected.8871402b48") })
                }
                .onChange(of: selectedVaultId) { newId in loadVaultRules(vaultId: newId) }

                TextEditor(text: $vaultIgnoreText)
                    .font(.system(.callout, design: .monospaced))
                    .frame(minHeight: 175, idealHeight: 220, maxHeight: 260)
                    .padding(6)
                    .background(Color(NSColor.textBackgroundColor), in: RoundedRectangle(cornerRadius: 6))
                    .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(Color.secondary.opacity(0.2)))
                    .accessibilityLabel(L("ui.library_ignore_rule_editor.1c5041a3b3"))

                if showVaultSavedToast {
                    Label(L("ignore_vault_saved"), systemImage: "checkmark.circle.fill")
                        .font(.caption).foregroundStyle(.green)
                        .fixedSize(horizontal: false, vertical: true)
                }
                if let error = vaultSaveErrorMessage {
                    Text(error).font(.caption).foregroundStyle(.red)
                        .fixedSize(horizontal: false, vertical: true).help(error)
                }
                CDAdaptiveActions {
                    Button(L("ignore_reset_default")) { vaultIgnoreText = VaultIgnoreManager.defaultContent }
                        .buttonStyle(.bordered)
                    Button(L("ignore_vault_save")) { saveVaultRules() }
                        .buttonStyle(.borderedProminent)
                        .disabled(selectedVaultId.isEmpty)
                }
                .frame(maxWidth: .infinity, alignment: .trailing)
            }
        } footer: {
            Text(L("ui.edit_clouddriveignore_for_the_selected_library.5d2f364893"))
        }
    }

    // MARK: - 全局规则增删与持久化
    
    private func addPattern() {
        let trimmed = newPattern.trimmingCharacters(in: .whitespaces)
        guard !trimmed.isEmpty else { return }
        if !globalPatterns.contains(trimmed) {
            globalPatterns.append(trimmed)
            saveSettings()
        }
        newPattern = ""
    }
    
    private func removePattern(_ pattern: String) {
        globalPatterns.removeAll { $0 == pattern }
        saveSettings()
    }
    
    private func loadSettings() {
        let settingsFile = CloudDrivePaths.sharedDirectory.appendingPathComponent("settings.json")
        guard let data = try? Data(contentsOf: settingsFile),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            self.globalPatterns = IgnoreRuleEngine.shared.getGlobalPatterns()
            self.enableBuiltinRules = IgnoreRuleEngine.shared.enableBuiltinRules
            return
        }
        
        if let patterns = json["globalIgnorePatterns"] as? [String] {
            self.globalPatterns = patterns
        } else {
            self.globalPatterns = IgnoreRuleEngine.shared.getGlobalPatterns()
        }
        
        if let builtin = json["enableBuiltinIgnoreRules"] as? Bool {
            self.enableBuiltinRules = builtin
            IgnoreRuleEngine.shared.enableBuiltinRules = builtin
        }
    }
    
    private func saveSettings() {
        IgnoreRuleEngine.shared.setGlobalPatterns(globalPatterns)
        IgnoreRuleEngine.shared.enableBuiltinRules = enableBuiltinRules
        
        let settingsFile = CloudDrivePaths.sharedDirectory.appendingPathComponent("settings.json")
        var json: [String: Any] = [:]
        if let data = try? Data(contentsOf: settingsFile),
           let existing = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
            json = existing
        }
        
        json["globalIgnorePatterns"] = globalPatterns
        json["enableBuiltinIgnoreRules"] = enableBuiltinRules
        
        if let outputData = try? JSONSerialization.data(withJSONObject: json, options: [.prettyPrinted]) {
            try? outputData.write(to: settingsFile, options: .atomic)
        }
        // REQ001-D.6.1.1：全局规则写盘后发射跨进程分布式通知（appex 重读 settings.json）
        // 顺序硬约束：先写盘后 post（接收方回读必须见到新值）
        VaultIgnoreManager.shared.postGlobalRulesChanged()
    }
    
    // MARK: - 加密库专属规则读取与保存
    
    private func loadVaultRules(vaultId: String) {
        guard !vaultId.isEmpty else { return }
        let db = VFSDatabase(vaultId: vaultId)
        do {
            if let cached = try db.getIgnoreRules(), !cached.isEmpty {
                self.vaultIgnoreText = cached
            } else {
                self.vaultIgnoreText = VaultIgnoreManager.defaultContent
            }
        } catch {
            // DEF-110（AD-21 ②）：门面已改 throws，catch 后记录可见日志并回退默认模板（既有 defaultContent 语义保留）。
            Logger.shared.warning(.sync, "IgnoreSettingsView: Failed to load cached ignore rules for vault \(vaultId): \(error.localizedDescription)")
            self.vaultIgnoreText = VaultIgnoreManager.defaultContent
        }
    }
    
    private func saveVaultRules() {
        guard !selectedVaultId.isEmpty else { return }
        // REQ001-D.6.1.1：收口至 VaultIgnoreManager.applyLocalRulesEdit
        // = db 落盘 → 引擎更新 → 跨进程分布式 post
        // DEF-113：applyLocalRulesEdit 已改 throws 透传 db 持久化失败，catch 后弹 toast 提示用户。
        do {
            try VaultIgnoreManager.shared.applyLocalRulesEdit(vaultId: selectedVaultId, content: vaultIgnoreText)
        } catch {
            Logger.shared.error(.sync, "IgnoreSettingsView: DEF-113 Failed to persist vault-specific ignore rules (database write failed; rules neither saved nor synced): \(error.localizedDescription)")
            // 注：未新增本地化键以免扩大范围至 LocalizationManager.swift；此处用字面量提示用户。
            withAnimation {
                vaultSaveErrorMessage = L("ui.unable_to_save_ignore_rules.ae831f3dae") + UIError(error)
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + 4.0) {
                withAnimation {
                    vaultSaveErrorMessage = nil
                }
            }
            return
        }

        withAnimation {
            showVaultSavedToast = true
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 2.5) {
            withAnimation {
                showVaultSavedToast = false
            }
        }
    }
}

// MARK: - 开发者预设选择面板

struct DeveloperPresetSheet: View {
    @Binding var currentPatterns: [String]
    var onApplied: () -> Void
    @Environment(\.dismiss) var dismiss
    @ObservedObject private var localization = LocalizationManager.shared
    
    @State private var selectedCategories: Set<String> = []
    
    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Text(L("preset_sheet_title"))
                    .font(.headline)
                Spacer()
                Button(L("close")) {
                    dismiss()
                }
                .keyboardShortcut(.cancelAction)
            }
            .padding()
            
            Divider()
            
            List {
                ForEach(Array(IgnoreRuleEngine.developerPresets.keys.sorted()), id: \.self) { category in
                    Section(header: HStack {
                        Toggle(localizedDeveloperPreset(category), isOn: Binding(
                            get: { selectedCategories.contains(category) },
                            set: { isSelected in
                                if isSelected {
                                    selectedCategories.insert(category)
                                } else {
                                    selectedCategories.remove(category)
                                }
                            }
                        ))
                        .toggleStyle(.checkbox)
                        .font(.subheadline)
                        .fontWeight(.medium)
                    }) {
                        ForEach(IgnoreRuleEngine.developerPresets[category] ?? [], id: \.self) { rule in
                            HStack {
                                Text(rule)
                                    .font(.system(.caption, design: .monospaced))
                                    .foregroundColor(.secondary)
                                Spacer()
                                if currentPatterns.contains(rule) {
                                    Text(L("preset_sheet_already_added"))
                                        .font(.caption2)
                                        .foregroundColor(.green)
                                }
                            }
                        }
                    }
                }
            }
            .listStyle(.inset)
            
            Divider()
            
            VStack(alignment: .trailing, spacing: 6) {
                CDAdaptiveActions {
                Button(L("preset_select_all")) {
                    selectedCategories = Set(IgnoreRuleEngine.developerPresets.keys)
                }
                Button(L("preset_deselect_all")) {
                    selectedCategories.removeAll()
                }
                }
                CDAdaptiveActions {
                Button(L("cancel")) {
                    dismiss()
                }
                Button(L("preset_import_selected")) {
                    applySelected()
                    dismiss()
                }
                .buttonStyle(.borderedProminent)
                .disabled(selectedCategories.isEmpty)
                }
            }
            .frame(maxWidth: .infinity, alignment: .trailing)
            .padding()
        }
        .frame(minWidth: 520, idealWidth: 640, minHeight: 480, idealHeight: 520)
    }
    
    private func applySelected() {
        for category in selectedCategories {
            if let rules = IgnoreRuleEngine.developerPresets[category] {
                for rule in rules {
                    if !currentPatterns.contains(rule) {
                        currentPatterns.append(rule)
                    }
                }
            }
        }
        onApplied()
    }
}
