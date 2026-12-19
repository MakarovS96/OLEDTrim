import SwiftUI

private let mint = Color(red: 0.36, green: 0.91, blue: 0.77)
private let pink = Color(red: 1, green: 0.46, blue: 0.70)
private let panel = Color(white: 0.135)
private let muted = Color(white: 0.72)

private struct Mark: View {
    var body: some View {
        ZStack {
            ForEach(0..<3) { i in
                Capsule().fill([pink, Color.white, mint][i])
                    .frame(width: 30, height: 5)
                    .offset(x: CGFloat(1-i) * 3, y: CGFloat(i-1) * 9)
            }
        }.frame(width: 41, height: 40)
    }
}

struct Controls: View {
    @ObservedObject var session: Session
    let login: LoginItem

    func column(_ label: String, _ image: NSImage, _ color: Color) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 7) {
                Circle().fill(color).frame(width: 7, height: 7)
                Text(label).font(.system(size: 13, weight: .medium))
            }
            Image(nsImage: image).interpolation(.none).frame(width: 302, height: 164)
                .clipShape(RoundedRectangle(cornerRadius: 11))
        }
    }
    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            HStack(spacing: 12) {
                Mark()
                VStack(alignment: .leading, spacing: 2) {
                    Text("OLEDTrim").font(.system(size: 23, weight: .bold))
                    Text("Компенсация цветной каймы").foregroundStyle(muted)
                }
                Spacer()
                VStack(alignment: .trailing, spacing: 4) {
                    Text(session.target == nil ? "TYPEC недоступен" : "TYPEC  ·  APT0322").bold()
                    if let t = session.target {
                        Text("2048 × 1280\(t.scale == 2 ? " HiDPI" : "")  ·  \(t.refresh) Гц")
                            .monospacedDigit().foregroundStyle(muted)
                    } else {
                        Text("Нужен режим 2048 × 1280").foregroundStyle(.orange)
                    }
                }
            }
            HStack(spacing: 16) {
                column("Оригинал", session.original, muted)
                column("С коррекцией", session.preview, mint)
            }
            Text("Сравни текст на TYPEC с обычного расстояния. Ищи минимум розовой и зелёной каймы.")
                .font(.system(size: 12)).foregroundStyle(muted)
            VStack(spacing: 13) {
                HStack {
                    Text("Цвет сверху у белых букв").fontWeight(.medium)
                    Spacer()
                    Picker("", selection: $session.reverse) {
                        Text("Розовый").tag(false)
                        Text("Зелёный").tag(true)
                    }.labelsHidden().pickerStyle(.segmented).frame(width: 225)
                }
                HStack {
                    Text("Сдвиг каналов").fontWeight(.medium)
                    Slider(value: $session.strength, in: 0...0.35, step: 0.01).padding(.horizontal, 8)
                    Text(String(format: "%.2f px", session.strength)).monospacedDigit()
                        .foregroundStyle(mint).frame(width: 61)
                    Button("Сбросить") { session.reset() }.buttonStyle(.borderless)
                }
                Divider()
                HStack {
                    Text("На экране корректировать только правую половину")
                    Spacer()
                    Toggle("Только правая половина", isOn: $session.split)
                        .labelsHidden().toggleStyle(.switch).controlSize(.small)
                }
                LoginToggle(login: login)
            }.padding(16).background(panel, in: RoundedRectangle(cornerRadius: 14))
            if !session.message.isEmpty {
                HStack {
                    Text(session.message).font(.system(size: 12)).foregroundStyle(.orange)
                        .lineLimit(3).fixedSize(horizontal: false, vertical: true)
                    if session.permissionMissing {
                        Spacer()
                        Button("Открыть настройки") {
                            NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture")!)
                        }
                    }
                }
            }
            HStack(spacing: 15) {
                VStack(alignment: .leading, spacing: 5) {
                    Text(session.running ? "Коррекция TYPEC включена" :
                         session.paused ? "Коррекция приостановлена" :
                         session.busy ? "Ожидание первого кадра…" : "Сейчас только образец")
                        .fontWeight(.semibold).foregroundStyle(session.running ? mint : .white)
                    Text(session.paused ? "Нажми «Отключить», чтобы отменить возобновление." :
                         session.engaged ? "Для остановки открой OLEDTrim в строке меню." :
                         "Для всего TYPEC нужен доступ к записи экрана.")
                    Text("Кадры обрабатываются на Mac без записи на диск.")
                }.font(.system(size: 12)).foregroundStyle(muted)
                Spacer()
                Button {
                    session.toggle()
                } label: {
                    Text(session.paused ? "Отключить" : session.engaged ? "Остановить" : "Включить на TYPEC")
                        .font(.system(size: 14, weight: .semibold)).foregroundStyle(.black)
                        .frame(width: 187, height: 42)
                        .background(session.isOn ? pink : mint, in: Capsule())
                }.buttonStyle(.plain).disabled(!session.canToggle)
                    .opacity(session.canToggle ? 1 : 0.45)
            }
        }.frame(width: 620).padding(.horizontal, 24).padding(.top, 20).padding(.bottom, 24)
          .background(Color(white: 0.087)).tint(mint).preferredColorScheme(.dark)
    }
}

private extension View {
    @ViewBuilder func trimGlass(tinted: Bool = false) -> some View {
        let shape = RoundedRectangle(cornerRadius: 21, style: .continuous)
        if #available(macOS 26.0, *) {
            glassEffect(.regular.tint(tinted ? mint.opacity(0.1) : Color.clear), in: shape)
        } else {
            background(.regularMaterial, in: shape)
        }
    }
}

// A separate presentation of the same session. No second capture or renderer.
struct StatusControls: View {
    @ObservedObject var session: Session
    let login: LoginItem
    let showWindow: () -> Void
    let quit: () -> Void

    private var state: String {
        if session.paused { return "Коррекция приостановлена" }
        if session.target == nil { return "TYPEC недоступен" }
        if session.busy { return "Запуск…" }
        return session.running ? "Коррекция включена" : "Коррекция выключена"
    }

    private func sample(_ title: String, _ image: NSImage, _ color: Color) -> some View {
        HStack(spacing: 0) {
            Text(title).font(.system(size: 12, weight: .semibold))
                .foregroundStyle(color).frame(width: 38)
            Image(nsImage: image).interpolation(.none)
                .frame(width: 302, height: 64, alignment: .topLeading).clipped()
                .accessibilityLabel(title == "А" ? "Оригинал" : "С коррекцией")
        }.background(Color(white: 0.055))
    }

    var body: some View {
        VStack(spacing: 14) {
            HStack(spacing: 10) {
                Mark().scaleEffect(0.8)
                VStack(alignment: .leading, spacing: 3) {
                    Text("OLEDTrim").font(.system(size: 19, weight: .semibold))
                    if let t = session.target {
                        Text("TYPEC  ·  2048 × 1280  ·  \(t.refresh) Гц")
                            .font(.system(size: 12)).foregroundStyle(.secondary)
                    } else {
                        Text("Нужен TYPEC в режиме 2048 × 1280").font(.caption)
                    }
                }
                Spacer()
                Button(action: showWindow) {
                    Image(systemName: "macwindow").font(.system(size: 16))
                        .frame(width: 30, height: 30)
                }.buttonStyle(.borderless).help("Открыть окно калибровки")
                 .accessibilityLabel("Открыть окно калибровки")
            }
            HStack {
                Circle().fill(session.paused ? Color.orange : session.engaged ? mint : muted).frame(width: 8, height: 8)
                Text(state).font(.system(size: 14, weight: .semibold))
                Spacer()
                Toggle("Коррекция TYPEC", isOn: Binding(get: { session.isOn }, set: { value in
                    if value != session.isOn { session.toggle() }
                })).labelsHidden().toggleStyle(.switch)
                    .disabled(!session.canToggle)
                    .help(session.paused ? "Отменить возобновление коррекции" : "Коррекция TYPEC")
            }.padding(.horizontal, 16).frame(height: 52).trimGlass(tinted: session.engaged)
            if !session.message.isEmpty {
                VStack(alignment: .leading, spacing: 4) {
                    Text(session.message).font(.caption).foregroundStyle(.orange)
                        .fixedSize(horizontal: false, vertical: true).lineLimit(3)
                    if session.permissionMissing {
                        Button("Открыть настройки") {
                            NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture")!)
                        }.buttonStyle(.borderless)
                    }
                }.frame(maxWidth:.infinity, alignment:.leading)
            }
            VStack(spacing: 8) {
                HStack {
                    Text("А  Оригинал").foregroundStyle(.secondary)
                    Spacer()
                    Text("Б  С коррекцией").foregroundStyle(mint)
                }.font(.system(size: 12, weight: .medium)).padding(.horizontal, 4)
                VStack(spacing: 0) {
                    sample("А", session.original, muted)
                    Divider()
                    sample("Б", session.preview, mint)
                }.clipShape(RoundedRectangle(cornerRadius: 16,style:.continuous))
            }
            VStack(alignment: .leading, spacing: 11) {
                HStack {
                    Text("Сдвиг каналов").fontWeight(.medium)
                    Spacer()
                    Text(String(format:"%.2f px", session.strength))
                        .monospacedDigit().foregroundStyle(mint)
                    Stepper("Шаг 0,01 пикселя", value: $session.strength, in: 0...0.35, step: 0.01)
                        .labelsHidden().controlSize(.small)
                }
                Slider(value: $session.strength, in: 0...0.35, step: 0.01)
                    .accessibilityLabel("Сдвиг каналов")
                HStack {
                    Text("Кайма сверху")
                    Spacer()
                    Picker("Цвет сверху",selection: $session.reverse) {
                        Text("Розовая").tag(false)
                        Text("Зелёная").tag(true)
                    }.labelsHidden().pickerStyle(.segmented).frame(width: 181)
                }
                Divider()
                HStack {
                    Text("Только правая половина")
                    Spacer()
                    Toggle("Только правая половина", isOn: $session.split)
                        .labelsHidden().toggleStyle(.switch).controlSize(.small)
                }
                LoginToggle(login: login)
            }.padding(16).trimGlass()
            HStack {
                Button(action: { session.reset() }) { Label("Сбросить",systemImage:"arrow.counterclockwise") }
                    .help("Сбросить настройки коррекции")
                Spacer()
                Button(action: quit) { Label("Выйти",systemImage:"power") }
                    .help("Завершить OLEDTrim")
            }.buttonStyle(.borderless).font(.system(size: 13,weight: .medium)).padding(.horizontal, 5)
        }
        .frame(width: 340).padding(16).tint(mint).preferredColorScheme(.dark)
    }
}
