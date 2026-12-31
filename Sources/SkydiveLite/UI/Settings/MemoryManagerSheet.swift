import SwiftUI

struct MemoryManagerSheet: View {
    var isDark: Bool
    var isEnglish: Bool
    var accentColor: Color
    var onCompact: () -> Void = {}

    @Environment(\.dismiss) private var dismiss
    @State private var selectedTab: Tab = .longTerm
    @State private var searchQuery = ""

    // Long-term add/edit state
    @State private var showAddLongTerm = false
    @State private var newCategory: LongTermMemoryEntry.Category = .preference
    @State private var newScope = "global"
    @State private var newRule = ""

    @State private var editingLongID: String?
    @State private var editLongCategory: LongTermMemoryEntry.Category = .preference
    @State private var editLongScope = "global"
    @State private var editLongRule = ""

    // Short-term edit state
    @State private var editingShortID: UUID?
    @State private var editShortTask = ""
    @State private var editShortSummary = ""
    @State private var editShortNotesText = ""

    private enum Tab: String, CaseIterable {
        case longTerm
        case shortTerm
    }

    private func t(_ zh: String, _ en: String) -> String { isEnglish ? en : zh }
    private var fontWeight: Font.Weight { isDark ? .light : .regular }
    private var bg: Color { isDark ? Color(red: 24/255, green: 24/255, blue: 24/255) : .white }
    private var headerBg: Color { isDark ? Color(red: 34/255, green: 34/255, blue: 34/255) : Color(red: 245/255, green: 245/255, blue: 246/255) }
    private var primaryText: Color { isDark ? .white : Color.black.opacity(0.9) }
    private var secondaryText: Color { isDark ? Color.white.opacity(0.56) : Color.black.opacity(0.52) }
    private var dividerColor: Color { isDark ? Color.white.opacity(0.09) : Color.black.opacity(0.08) }
    private var surfaceFill: Color { isDark ? Color.white.opacity(0.06) : Color.black.opacity(0.04) }
    private var surfaceBorder: Color { isDark ? Color.white.opacity(0.11) : Color.black.opacity(0.09) }

    private var store: MemoryStore { MemoryStore.shared }

    private static let dateFormatter: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "yyyy-MM-dd HH:mm"
        return f
    }()

    var body: some View {
        VStack(spacing: 0) {
            header
            Rectangle().fill(dividerColor).frame(height: 1)
            toolbar
            Rectangle().fill(dividerColor).frame(height: 1)

            ScrollView {
                LazyVStack(spacing: 0) {
                    if selectedTab == .longTerm {
                        longTermList
                    } else {
                        shortTermList
                    }
                }
                .padding(.horizontal, 20)
                .padding(.vertical, 10)
            }
            .background(bg)
        }
        .frame(width: 680, height: 520)
        .background(bg)
    }

    private var header: some View {
        HStack(spacing: 12) {
            VStack(alignment: .leading, spacing: 2) {
                Text(t("记忆检索与管理", "Memory Search & Manage"))
                    .font(.system(size: 14, weight: fontWeight))
                    .foregroundStyle(primaryText)
                Text(store.storageSizeDescription)
                    .font(.system(size: 11, weight: fontWeight))
                    .foregroundStyle(secondaryText)
            }

            Spacer()

            HStack(spacing: 2) {
                ForEach(Tab.allCases, id: \.self) { tab in
                    let active = selectedTab == tab
                    Button {
                        selectedTab = tab
                        editingLongID = nil
                        editingShortID = nil
                    } label: {
                        Text(tab == .longTerm
                             ? t("长期记忆 (\(store.longTermCount))", "Long-Term (\(store.longTermCount))")
                             : t("短期记忆 (\(store.shortTermCount))", "Short-Term (\(store.shortTermCount))"))
                            .font(.system(size: 12, weight: fontWeight))
                            .foregroundStyle(active ? .white : secondaryText)
                            .frame(width: 118, height: 26)
                            .background(
                                active ? accentColor : Color.clear,
                                in: RoundedRectangle(cornerRadius: 7, style: .continuous)
                            )
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(2)
            .background(surfaceFill, in: RoundedRectangle(cornerRadius: 9, style: .continuous))

            Button {
                dismiss()
            } label: {
                Text(t("完成", "Done"))
                    .font(.system(size: 12, weight: fontWeight))
                    .foregroundStyle(primaryText)
                    .frame(width: 56, height: 28)
                    .background(surfaceFill, in: RoundedRectangle(cornerRadius: 9, style: .continuous))
                    .overlay(RoundedRectangle(cornerRadius: 9, style: .continuous).stroke(surfaceBorder, lineWidth: 1))
            }
            .buttonStyle(.plain)
        }
        .padding(.horizontal, 20)
        .frame(height: 54)
        .background(headerBg)
    }

    private var toolbar: some View {
        HStack(spacing: 10) {
            HStack(spacing: 7) {
                Image(systemName: "magnifyingglass")
                    .font(.system(size: 12, weight: fontWeight))
                    .foregroundStyle(secondaryText)
                TextField(
                    t("检索全部记忆（支持中英文关键词、应用名）", "Search all memories (keywords or app scope)"),
                    text: $searchQuery
                )
                .textFieldStyle(.plain)
                .font(.system(size: 12.5, weight: fontWeight))
                .foregroundStyle(primaryText)
                if !searchQuery.isEmpty {
                    Button {
                        searchQuery = ""
                    } label: {
                        Image(systemName: "xmark.circle.fill")
                            .font(.system(size: 12))
                            .foregroundStyle(secondaryText)
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(.horizontal, 10)
            .frame(height: 28)
            .background(surfaceFill, in: RoundedRectangle(cornerRadius: 9, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 9, style: .continuous).stroke(surfaceBorder, lineWidth: 1))

            Button {
                onCompact()
            } label: {
                Text(store.isCompacting ? t("压缩中", "Working") : t("压缩", "Compact"))
                    .font(.system(size: 12, weight: fontWeight))
                    .foregroundStyle(store.isCompacting ? secondaryText : primaryText)
                    .frame(width: 58, height: 28)
                    .background(surfaceFill, in: RoundedRectangle(cornerRadius: 9, style: .continuous))
                    .overlay(RoundedRectangle(cornerRadius: 9, style: .continuous).stroke(surfaceBorder, lineWidth: 1))
            }
            .buttonStyle(.plain)
            .disabled(store.isCompacting)

            if selectedTab == .longTerm {
                Button {
                    showAddLongTerm.toggle()
                } label: {
                    Text(showAddLongTerm ? t("收起", "Hide") : t("新增", "Add"))
                        .font(.system(size: 12, weight: fontWeight))
                        .foregroundStyle(primaryText)
                        .frame(width: 58, height: 28)
                        .background(surfaceFill, in: RoundedRectangle(cornerRadius: 9, style: .continuous))
                        .overlay(RoundedRectangle(cornerRadius: 9, style: .continuous).stroke(surfaceBorder, lineWidth: 1))
                }
                .buttonStyle(.plain)
            }
        }
        .padding(.horizontal, 20)
        .frame(height: 48)
        .background(bg)
    }

    @ViewBuilder
    private var longTermList: some View {
        if showAddLongTerm {
            VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: 8) {
                    categoryPicker(selection: $newCategory)
                    TextField(t("作用域（global 或 bundle ID）", "Scope (global or bundle ID)"), text: $newScope)
                        .textFieldStyle(.plain)
                        .font(.system(size: 12, weight: fontWeight))
                        .foregroundStyle(primaryText)
                        .padding(.horizontal, 9)
                        .frame(width: 210, height: 28)
                        .background(surfaceFill, in: RoundedRectangle(cornerRadius: 9, style: .continuous))
                        .overlay(RoundedRectangle(cornerRadius: 9, style: .continuous).stroke(surfaceBorder, lineWidth: 1))
                    Spacer()
                    Button {
                        if store.addOrUpdateLongTermEntry(
                            id: nil,
                            category: newCategory,
                            scope: newScope,
                            rule: newRule,
                            source: "user_manual"
                        ) {
                            newRule = ""
                            showAddLongTerm = false
                        }
                    } label: {
                        Text(t("保存", "Save"))
                            .font(.system(size: 12, weight: fontWeight))
                            .foregroundStyle(.white)
                            .frame(width: 58, height: 28)
                            .background(accentColor, in: RoundedRectangle(cornerRadius: 9, style: .continuous))
                    }
                    .buttonStyle(.plain)
                }
                TextField(t("输入要长期记住的偏好或经验…", "Enter a preference or lesson to remember…"), text: $newRule)
                    .textFieldStyle(.plain)
                    .font(.system(size: 12.5, weight: fontWeight))
                    .foregroundStyle(primaryText)
                    .padding(.horizontal, 10)
                    .frame(height: 30)
                    .background(surfaceFill, in: RoundedRectangle(cornerRadius: 9, style: .continuous))
                    .overlay(RoundedRectangle(cornerRadius: 9, style: .continuous).stroke(surfaceBorder, lineWidth: 1))
            }
            .padding(.vertical, 10)
            Rectangle().fill(dividerColor).frame(height: 1)
        }

        let entries = store.searchLongTerm(query: searchQuery)
        if entries.isEmpty {
            emptyState(t("没有匹配的长期记忆", "No matching long-term memories"))
        } else {
            ForEach(entries) { entry in
                if editingLongID == entry.id {
                    VStack(alignment: .leading, spacing: 8) {
                        HStack(spacing: 8) {
                            categoryPicker(selection: $editLongCategory)
                            TextField("global", text: $editLongScope)
                                .textFieldStyle(.plain)
                                .font(.system(size: 12, weight: fontWeight))
                                .foregroundStyle(primaryText)
                                .padding(.horizontal, 9)
                                .frame(width: 210, height: 28)
                                .background(surfaceFill, in: RoundedRectangle(cornerRadius: 9, style: .continuous))
                                .overlay(RoundedRectangle(cornerRadius: 9, style: .continuous).stroke(surfaceBorder, lineWidth: 1))
                            Spacer()
                            actionButton(t("取消", "Cancel")) { editingLongID = nil }
                            Button {
                                _ = store.addOrUpdateLongTermEntry(
                                    id: entry.id,
                                    category: editLongCategory,
                                    scope: editLongScope,
                                    rule: editLongRule,
                                    source: entry.source
                                )
                                editingLongID = nil
                            } label: {
                                Text(t("更新", "Update"))
                                    .font(.system(size: 12, weight: fontWeight))
                                    .foregroundStyle(.white)
                                    .frame(width: 56, height: 28)
                                    .background(accentColor, in: RoundedRectangle(cornerRadius: 9, style: .continuous))
                            }
                            .buttonStyle(.plain)
                        }
                        TextField("", text: $editLongRule)
                            .textFieldStyle(.plain)
                            .font(.system(size: 12.5, weight: fontWeight))
                            .foregroundStyle(primaryText)
                            .padding(.horizontal, 10)
                            .frame(height: 30)
                            .background(surfaceFill, in: RoundedRectangle(cornerRadius: 9, style: .continuous))
                            .overlay(RoundedRectangle(cornerRadius: 9, style: .continuous).stroke(surfaceBorder, lineWidth: 1))
                    }
                    .padding(.vertical, 12)
                } else {
                    HStack(alignment: .top, spacing: 12) {
                        VStack(alignment: .leading, spacing: 4) {
                            HStack(spacing: 8) {
                                Text(entry.category == .preference ? t("偏好", "Preference") : t("经验", "Lesson"))
                                    .font(.system(size: 11, weight: fontWeight))
                                    .foregroundStyle(accentColor)
                                Text(entry.scope)
                                    .font(.system(size: 11, weight: fontWeight))
                                    .foregroundStyle(secondaryText)
                                Text("·")
                                    .font(.system(size: 11, weight: fontWeight))
                                    .foregroundStyle(secondaryText)
                                Text(Self.dateFormatter.string(from: entry.updatedAt))
                                    .font(.system(size: 11, weight: fontWeight))
                                    .foregroundStyle(secondaryText)
                                Text("· ×\(entry.hitCount)")
                                    .font(.system(size: 11, weight: fontWeight))
                                    .foregroundStyle(secondaryText)
                            }
                            Text(entry.rule)
                                .font(.system(size: 12.5, weight: fontWeight))
                                .foregroundStyle(primaryText)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                        Spacer()
                        HStack(spacing: 8) {
                            borderlessAction(t("更新", "Edit")) {
                                editLongCategory = entry.category
                                editLongScope = entry.scope
                                editLongRule = entry.rule
                                editingLongID = entry.id
                            }
                            borderlessAction(t("删除", "Delete"), tint: .red.opacity(0.85)) {
                                store.deleteLongTermEntry(id: entry.id)
                            }
                        }
                    }
                    .padding(.vertical, 12)
                }
                Rectangle().fill(dividerColor).frame(height: 1)
            }
        }
    }

    @ViewBuilder
    private var shortTermList: some View {
        let records = store.searchShortTerm(query: searchQuery)
        if records.isEmpty {
            emptyState(t("没有匹配的短期记忆", "No matching short-term memories"))
        } else {
            ForEach(records) { rec in
                if editingShortID == rec.id {
                    VStack(alignment: .leading, spacing: 8) {
                        HStack {
                            Text(Self.dateFormatter.string(from: rec.updatedAt))
                                .font(.system(size: 11, weight: fontWeight))
                                .foregroundStyle(secondaryText)
                            Spacer()
                            actionButton(t("取消", "Cancel")) { editingShortID = nil }
                            Button {
                                let notes = editShortNotesText
                                    .components(separatedBy: "\n")
                                    .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                                    .filter { !$0.isEmpty }
                                store.updateShortTermTask(
                                    id: rec.id,
                                    task: editShortTask,
                                    resultSummary: editShortSummary,
                                    userNotes: notes
                                )
                                editingShortID = nil
                            } label: {
                                Text(t("更新", "Update"))
                                    .font(.system(size: 12, weight: fontWeight))
                                    .foregroundStyle(.white)
                                    .frame(width: 56, height: 28)
                                    .background(accentColor, in: RoundedRectangle(cornerRadius: 9, style: .continuous))
                            }
                            .buttonStyle(.plain)
                        }
                        TextField(t("任务指令", "Task instruction"), text: $editShortTask)
                            .textFieldStyle(.plain)
                            .font(.system(size: 12.5, weight: fontWeight))
                            .foregroundStyle(primaryText)
                            .padding(.horizontal, 10)
                            .frame(height: 28)
                            .background(surfaceFill, in: RoundedRectangle(cornerRadius: 9, style: .continuous))
                            .overlay(RoundedRectangle(cornerRadius: 9, style: .continuous).stroke(surfaceBorder, lineWidth: 1))
                        TextField(t("结果摘要", "Result summary"), text: $editShortSummary)
                            .textFieldStyle(.plain)
                            .font(.system(size: 12, weight: fontWeight))
                            .foregroundStyle(primaryText)
                            .padding(.horizontal, 10)
                            .frame(height: 28)
                            .background(surfaceFill, in: RoundedRectangle(cornerRadius: 9, style: .continuous))
                            .overlay(RoundedRectangle(cornerRadius: 9, style: .continuous).stroke(surfaceBorder, lineWidth: 1))
                        TextField(t("补充说明/纠偏备注（每行一条）", "Notes / corrections (one per line)"), text: $editShortNotesText, axis: .vertical)
                            .textFieldStyle(.plain)
                            .font(.system(size: 12, weight: fontWeight))
                            .foregroundStyle(primaryText)
                            .lineLimit(2...4)
                            .padding(.horizontal, 10)
                            .padding(.vertical, 6)
                            .background(surfaceFill, in: RoundedRectangle(cornerRadius: 9, style: .continuous))
                            .overlay(RoundedRectangle(cornerRadius: 9, style: .continuous).stroke(surfaceBorder, lineWidth: 1))
                    }
                    .padding(.vertical, 12)
                } else {
                    HStack(alignment: .top, spacing: 12) {
                        VStack(alignment: .leading, spacing: 4) {
                            HStack(spacing: 8) {
                                Text(Self.dateFormatter.string(from: rec.updatedAt))
                                    .font(.system(size: 11, weight: fontWeight))
                                    .foregroundStyle(secondaryText)
                                Text("·")
                                    .font(.system(size: 11, weight: fontWeight))
                                    .foregroundStyle(secondaryText)
                                Text(rec.outcome)
                                    .font(.system(size: 11, weight: fontWeight))
                                    .foregroundStyle(accentColor)
                                if !rec.appsTouched.isEmpty {
                                    Text("· \(rec.appsTouched.joined(separator: ", "))")
                                        .font(.system(size: 11, weight: fontWeight))
                                        .foregroundStyle(secondaryText)
                                        .lineLimit(1)
                                }
                            }
                            Text(rec.task)
                                .font(.system(size: 12.5, weight: fontWeight))
                                .foregroundStyle(primaryText)
                                .fixedSize(horizontal: false, vertical: true)
                            if !rec.resultSummary.isEmpty {
                                Text(rec.resultSummary)
                                    .font(.system(size: 11.5, weight: fontWeight))
                                    .foregroundStyle(secondaryText)
                                    .lineLimit(2)
                            }
                            if !rec.userNotes.isEmpty {
                                Text(t("备注：", "Notes: ") + rec.userNotes.joined(separator: "；"))
                                    .font(.system(size: 11.5, weight: fontWeight))
                                    .foregroundStyle(primaryText.opacity(0.78))
                                    .fixedSize(horizontal: false, vertical: true)
                            }
                        }
                        Spacer()
                        HStack(spacing: 8) {
                            borderlessAction(t("更新", "Edit")) {
                                editShortTask = rec.task
                                editShortSummary = rec.resultSummary
                                editShortNotesText = rec.userNotes.joined(separator: "\n")
                                editingShortID = rec.id
                            }
                            borderlessAction(t("删除", "Delete"), tint: .red.opacity(0.85)) {
                                store.deleteShortTermTask(id: rec.id)
                            }
                        }
                    }
                    .padding(.vertical, 12)
                }
                Rectangle().fill(dividerColor).frame(height: 1)
            }
        }
    }

    private func categoryPicker(selection: Binding<LongTermMemoryEntry.Category>) -> some View {
        HStack(spacing: 2) {
            ForEach([LongTermMemoryEntry.Category.preference, .lesson], id: \.self) { cat in
                let active = selection.wrappedValue == cat
                Button {
                    selection.wrappedValue = cat
                } label: {
                    Text(cat == .preference ? t("偏好", "Pref") : t("经验", "Lesson"))
                        .font(.system(size: 12, weight: fontWeight))
                        .foregroundStyle(active ? .white : secondaryText)
                        .frame(width: 56, height: 24)
                        .background(active ? accentColor : Color.clear, in: RoundedRectangle(cornerRadius: 6, style: .continuous))
                }
                .buttonStyle(.plain)
            }
        }
        .padding(2)
        .background(surfaceFill, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
    }

    private func actionButton(_ title: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title)
                .font(.system(size: 12, weight: fontWeight))
                .foregroundStyle(primaryText)
                .frame(width: 56, height: 28)
                .background(surfaceFill, in: RoundedRectangle(cornerRadius: 9, style: .continuous))
                .overlay(RoundedRectangle(cornerRadius: 9, style: .continuous).stroke(surfaceBorder, lineWidth: 1))
        }
        .buttonStyle(.plain)
    }

    private func borderlessAction(_ title: String, tint: Color? = nil, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title)
                .font(.system(size: 12, weight: fontWeight))
                .foregroundStyle(tint ?? secondaryText)
        }
        .buttonStyle(.plain)
    }

    private func emptyState(_ text: String) -> some View {
        Text(text)
            .font(.system(size: 12.5, weight: fontWeight))
            .foregroundStyle(secondaryText)
            .frame(maxWidth: .infinity)
            .padding(.vertical, 56)
    }
}
