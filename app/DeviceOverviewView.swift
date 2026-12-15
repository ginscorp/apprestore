import SwiftUI

struct DeviceOverviewView:View {
    @ObservedObject private var interface = InterfaceSettings.shared
    @StateObject private var state = PassportViewState()
    @ObservedObject var work:DeviceWorkspace
    @ObservedObject var monitor:BatteryMonitor
    private var blocked:Bool { work.app.busy || work.busy || work.photos.busy || monitor.busy || work.app.preview }
    private var compactDate:Date.FormatStyle { Date.FormatStyle(date:.abbreviated,time:.shortened).locale(interface.locale) }

    var body:some View {
        ScrollView {
            VStack(alignment:.leading,spacing:18) {
                hero
                if let device=work.overview {
                    HStack(alignment:.top,spacing:16) {
                        storage(device).frame(maxWidth:.infinity,alignment:.leading)
                        battery(device).frame(maxWidth:.infinity,alignment:.leading)
                    }
                    contentSummary(device)
                } else {
                    Text(L("Быстрый доступ")).font(.title2.bold()).padding(.top,8)
                    HStack(spacing:14) {
                        shortcut(.catalog,"Найди приложение по названию или App ID.")
                        shortcut(.battery,"Проверь заряд и историю батареи Mac.")
                        shortcut(.archive,"Открой данные из локальной копии.")
                    }
                }
            }.padding(24).frame(maxWidth:1200)
        }.frame(maxWidth:.infinity).background(Palette.canvas)
         .sheet(item:$state.presented){presentation in DevicePassportPanel(observation:presentation.observation){state.presented=nil}}
    }

    private func shortcut(_ tab:WorkspaceTab,_ text:String)->some View {
        Button {
            if tab == .battery {monitor.scope="mac"}
            work.tab=tab
        } label:{
            VStack(alignment:.leading,spacing:12) {
                HStack {WorkspaceGlyph(tab:tab,size:36);Spacer();Image(systemName:"arrow.up.right").foregroundStyle(.secondary)}
                Text(tab.title).font(.headline)
                Text(L(text)).foregroundStyle(.secondary).fixedSize(horizontal:false,vertical:true)
                Spacer(minLength:0)
            }.padding(18).frame(maxWidth:.infinity,minHeight:158,alignment:.topLeading).restoreSurface()
        }.buttonStyle(.plain)
    }

    private var connectionTitle:String {
        if work.overview != nil {return L("Подключено по USB")}
        if work.device?.paired == false {return L("Подтверди доверие на iPhone")}
        if work.device != nil {return L("iPhone подключен")}
        return L(work.app.devices.isEmpty ? "Готов к подключению":"Выбери iPhone")
    }
    private var hero:some View {
        VStack(alignment:.leading,spacing:12) {
            HStack(spacing:7) {
                Circle().fill(work.overview != nil ? Color.mint : Color.cyan).frame(width:7,height:7)
                Text(connectionTitle).font(.callout.weight(.medium))
                if monitor.busy {ProgressView().controlSize(.small)}
            }
            if let device=work.overview {
                Text(device.name).font(.system(size:31,weight:.bold,design:.rounded)).lineLimit(1).minimumScaleFactor(0.7)
                Text(device.model+"   ·   "+(device.model.hasPrefix("iPad") ? "iPadOS ":"iOS ")+device.ios+"   ·   "+LF("Сборка %@",device.build))
                    .foregroundStyle(.white.opacity(0.85)).textSelection(.enabled)
            } else {
                Text(L("Твой iPhone")).font(.system(size:31,weight:.bold,design:.rounded))
                Text(L(work.device?.paired == true ? "Сведения появятся после чтения устройства.":"Подключи устройство и подтверди доверие. Сведения появятся автоматически."))
                    .font(.body).foregroundStyle(.white.opacity(0.85)).fixedSize(horizontal:false,vertical:true)
            }
            HStack(spacing:16) {
                Button{Task{await monitor.refresh(target:work.app.target)}}label:{
                    Label(L("Обновить сведения"),systemImage:"arrow.clockwise")
                        .padding(.horizontal,13).padding(.vertical,8).background(.white.opacity(0.15),in:Capsule())
                }.disabled(blocked)
                if let phone=monitor.phone,let observation=monitor.observations[phone.device.id] {
                    Button{state.presented=PassportPresentation(observation:observation)}label:{
                        Label(L("Технический паспорт"),systemImage:"info.circle")
                    }
                }
            }.buttonStyle(.plain).font(.callout.weight(.semibold)).padding(.top,6)
        }.foregroundStyle(.white).padding(.leading,28).padding(.trailing,220).padding(.vertical,25)
         .frame(maxWidth:.infinity,minHeight:212,alignment:.leading)
         .background(alignment:.trailing) {
             DeviceIllustration(tablet:work.overview?.model.hasPrefix("iPad") == true)
                 .frame(width:274)
         }.background(DeviceBackdrop()).clipShape(RoundedRectangle(cornerRadius:22,style:.continuous))
    }

    private func storage(_ device:DeviceOverview)->some View {
        let settings=DeviceSettingsStorage(device.storage)
        return VStack(alignment:.leading,spacing:12) {
            HStack {
                Label(L("Хранилище"),systemImage:"internaldrive").font(.headline)
                Spacer()
                Button {Task{await work.readStorageSettings()}} label:{
                    Label(L("Сверить с настройками iPhone"),systemImage:"arrow.triangle.2.circlepath").labelStyle(.iconOnly)
                }.disabled(blocked).buttonStyle(.borderless).help(L("Сверить с настройками iPhone"))
            }
            if let usage=DeviceStorageUsage(device.storage) {
                let total=usage.total
                let available=min(settings?.available ?? usage.free,total)
                HStack(alignment:.firstTextBaseline,spacing:7) {
                    Text(humanSize(available)).font(.system(size:26,weight:.semibold,design:.rounded)).monospacedDigit()
                    Text(L(settings == nil ? "свободно по USB":"доступно по расчету iOS")).font(.callout).foregroundStyle(Palette.muted)
                }.lineLimit(1).minimumScaleFactor(0.76)
                GeometryReader{g in HStack(spacing:0) {
                    Rectangle().fill(LinearGradient(colors:[.indigo,.blue,.cyan],startPoint:.leading,endPoint:.trailing))
                        .frame(width:g.size.width*Double(total-available)/Double(total))
                    if let settings {Rectangle().fill(.orange).frame(width:g.size.width*Double(min(available,settings.purgeable))/Double(total))}
                    Spacer(minLength:0)
                }.background(.secondary.opacity(0.13)).clipShape(Capsule())}
                .frame(height:10).accessibilityHidden(true)
                HStack {Text(LF("Занято %@",humanSize(total-available)));Spacer();Text(humanSize(total))}
                    .font(.callout).foregroundStyle(Palette.muted)
                Spacer(minLength:0)
                if let settings {
                    HStack {Text(LF("Свободные блоки: %@",humanSize(settings.free)))
                        Spacer()
                        Text(LF("Может освободить iOS: %@",humanSize(settings.purgeable))).foregroundStyle(.orange)
                    }.font(.caption).lineLimit(2).minimumScaleFactor(0.82)
                    Text(LF("Последний расчет iOS: %@",settings.date.formatted(compactDate))).foregroundStyle(Palette.muted).font(.caption)
                } else {
                    Button(L("Сверить с настройками iPhone")){Task{await work.readStorageSettings()}}
                        .buttonStyle(.link).foregroundStyle(Palette.accent).disabled(blocked).help(L("Для показания как в настройках iPhone открой «Об этом устройстве» во время сверки."))
                }
            } else {
                Text(L("Свободное место пока недоступно. Обнови сведения устройства.")).foregroundStyle(.secondary)
                Spacer(minLength:0)
            }
        }.padding(20).frame(maxWidth:.infinity,minHeight:214,alignment:.topLeading).restoreSurface()
    }

    private func battery(_ device:DeviceOverview)->some View {
        VStack(alignment:.leading,spacing:12) {
            HStack {
                Label(L("Батарея"),systemImage:"battery.100percent").font(.headline)
                Spacer()
                Button {monitor.scope="iphone";work.tab = .battery} label:{
                    Label(L("Подробности и история"),systemImage:"chevron.right").labelStyle(.titleOnly)
                }.buttonStyle(.link).foregroundStyle(Palette.accent).font(.callout)
            }
            if let reading=device.battery_reading {
                let level=reading.charge_percent
                Text(formatted(level,"%")).font(.system(size:26,weight:.semibold,design:.rounded)).monospacedDigit()
                    .accessibilityLabel(L("Заряд")+" "+formatted(level,"%"))
                GeometryReader { g in
                    Capsule().fill(.secondary.opacity(0.13))
                    if let level {
                        Capsule().fill(LinearGradient(colors:level<20 ? [.orange,.red]:[.teal,.green],startPoint:.leading,endPoint:.trailing))
                            .frame(width:g.size.width*min(max(0,level/100),1))
                    }
                }.frame(height:10).accessibilityHidden(true)
                Spacer(minLength:0)
                HStack(spacing:6){
                    batteryValue("Состояние",reading.health,"%")
                    batteryValue("Циклы",reading.cycles,"")
                    batteryValue("Температура",reading.temperature_c," °C")
                }
            } else {
                Text(L("Показания батареи пока недоступны. Открой раздел «Батарея», чтобы снять отдельный замер.")).foregroundStyle(.secondary)
            }
        }.padding(20).frame(maxWidth:.infinity,minHeight:214,alignment:.topLeading).restoreSurface()
    }

    private func formatted(_ value:Double?,_ suffix:String)->String {
        value.map{$0.formatted(.number.locale(interface.locale).precision(.fractionLength(0...1)))+suffix} ?? "—"
    }
    private func batteryValue(_ label:String,_ value:Double?,_ suffix:String)->some View {
        VStack(alignment:.leading,spacing:6) {
            Text(L(label)).foregroundStyle(Palette.muted).font(.caption)
            Text(formatted(value,suffix)).font(.system(size:17,weight:.semibold,design:.rounded)).monospacedDigit()
        }.lineLimit(1).minimumScaleFactor(0.8).frame(maxWidth:.infinity,alignment:.leading).accessibilityElement(children:.combine)
    }

    private func contentSummary(_ device:DeviceOverview)->some View {
        VStack(alignment:.leading,spacing:18) {
            HStack {
                Text(L("Содержимое устройства")).font(.headline)
                Spacer()
                if let stamp=device.content_count_observed_at {Text(Date(timeIntervalSince1970:Double(stamp)).formatted(compactDate)).font(.caption).foregroundStyle(.secondary)}
            }
            HStack(spacing:14) {
                contentTile(device,"ApplicationCount","Приложения","square.grid.2x2.fill",.indigo)
                contentTile(device,"PhotoCount","Фото","photo.fill",.orange)
                contentTile(device,"VideoCount","Видео","video.fill",.purple)
                contentTile(device,"SongCount","Песни","music.note",.pink)
            }
            DisclosureGroup(L("Как считаются данные")) {
                VStack(alignment:.leading,spacing:6) {
                    Text(L("Фото и видео: видимая медиатека без скрытых, недавно удаленных и служебных записей. Оригиналы не загружаются."))
                    Text(L("Если iOS не передала показатель или метаданные превышают безопасный лимит, показывается «Нет данных»."))
                    if let id=work.device?.udid {Text(L("ID устройства")+" · #"+BatteryIdentity.hash("iphone:"+id).prefix(12).uppercased()).textSelection(.enabled)}
                }.frame(maxWidth:.infinity,alignment:.leading).padding(.top,6)
            }.font(.caption).foregroundStyle(.secondary)
        }.padding(20).restoreSurface()
    }
    private func contentTile(_ device:DeviceOverview,_ key:String,_ title:String,_ symbol:String,_ color:Color)->some View {
        let count=device.content_counts?[key].flatMap{(0...100_000_000).contains($0) ? $0:nil}
        let source=L(count == nil ? "Нет данных":device.content_count_sources?[key]=="apple_photos_aggregate" ? "Медиатека iPhone":"Сведения iOS")
        return VStack(alignment:.leading,spacing:9) {
            HStack(spacing:6) {Image(systemName:symbol).foregroundStyle(color);Text(L(title)).font(.callout).foregroundStyle(Palette.muted)}
            Text(count.map{$0.formatted(.number.locale(interface.locale))} ?? "—")
                .font(.system(size:24,weight:.semibold,design:.rounded)).monospacedDigit().lineLimit(1).minimumScaleFactor(0.7)
        }.frame(maxWidth:.infinity,alignment:.leading).help(source).accessibilityElement(children:.combine).accessibilityHint(source)
    }
}
