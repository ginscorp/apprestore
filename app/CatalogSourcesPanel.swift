import SwiftUI

struct CatalogSourcesPanel: View {
    @ObservedObject var model: AppModel
    let blocked: Bool
    @Environment(\.dismiss) private var dismiss

    private func state(_ source: CatalogStatus) -> String {
        if model.catalogFailed { return L("Сохранённые данные") }
        switch source.status {
        case "updated": return L("Получен список")
        case "unchanged": return L("Без изменений")
        case "bundled": return L("Из сборки")
        case "cached": return L("Сохранённые данные")
        case "updated_cache_write_failed": return L("Не удалось сохранить")
        case "offline": return L("Нет связи · сохранённый список")
        case "invalid_update_kept_previous", "large_removal_kept_previous": return L("Изменения отклонены")
        case "rate_limited": return L("Пауза по запросу источника")
        default: return L("Источник недоступен")
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 15) {
            HStack {
                Text(L("Источники каталога")).font(.headline)
                Spacer()
                if model.catalogRefreshing { ProgressView().controlSize(.small) }
                else if let date = model.catalogAttempt {
                    Text(date, format: .dateTime.day().month().hour().minute())
                        .font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                }
            }
            if model.catalogFailed {
                Text(L("Не удалось обновить каталог. Показаны сохраненные данные."))
                    .font(.callout).foregroundStyle(.secondary)
            }
            ForEach(model.statuses, id: \.source) { source in
                let healthy = source.checked && source.persisted && !model.catalogFailed
                HStack(spacing: 10) {
                    Image(systemName: healthy ? "checkmark.circle.fill" :
                          (model.catalogAttempt == nil ? "internaldrive" : "exclamationmark.triangle.fill"))
                        .foregroundStyle(healthy ? Color.green : (model.catalogAttempt == nil ? Color.secondary : Color.orange))
                        .frame(width: 19).accessibilityHidden(true)
                    VStack(alignment: .leading, spacing: 3) {
                        Text(source.title).fontWeight(.medium)
                        Text(state(source)).font(.caption).foregroundStyle(.secondary)
                    }
                    Spacer()
                    Text(String(source.count)).monospacedDigit()
                }
            }
            Text(L("Совпадения по App ID объединяются. Доступ к загрузке проверяет Apple."))
                .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            if !model.recentIDs.isEmpty {
                Divider()
                HStack {
                    Button(LF("Показать новые · %@", String(model.recentIDs.count))) {
                        model.showNewApps()
                        dismiss()
                    }.buttonStyle(.borderedProminent)
                    Spacer()
                    Button(L("Снять отметки")) { model.markCatalogRead(); dismiss() }
                        .help(L("Оставить приложения в каталоге и убрать отметки о новинках"))
                }
            }
            Divider()
            HStack {
                Button(L("Обновить каталоги")) { Task { await model.refresh() } }
                    .disabled(blocked || model.preview || model.busy || !model.account.isEmpty || model.catalogRefreshing)
                if !model.account.isEmpty {
                    Text(L("Можно обновить после выхода из аккаунта")).font(.caption).foregroundStyle(.secondary)
                }
                Spacer()
                Button(L("Готово")) { dismiss() }
            }
        }.padding(18).frame(width: 350)
    }
}
