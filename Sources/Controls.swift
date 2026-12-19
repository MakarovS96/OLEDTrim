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
                    Text(session.target == nil ? "TYPEC не найден" : "TYPEC  ·  APT0322").bold()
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
                    Toggle("На экране корректировать только правую половину", isOn: $session.split)
                        .toggleStyle(.switch).controlSize(.small)
                    Spacer()
                }
            }.padding(16).background(panel, in: RoundedRectangle(cornerRadius: 14))
            if !session.notice.isEmpty {
                HStack {
                    Text(session.notice).font(.system(size: 12)).foregroundStyle(.orange)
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
                         session.busy ? "Ожидание первого кадра…" : "Сейчас только образец")
                        .fontWeight(.semibold).foregroundStyle(session.running ? mint : .white)
                    Text(session.engaged ? "Для остановки открой OLEDTrim в строке меню." :
                         "Для всего TYPEC нужен доступ к записи экрана.")
                    Text("Кадры обрабатываются на Mac без записи на диск.")
                }.font(.system(size: 12)).foregroundStyle(muted)
                Spacer()
                Button {
                    session.toggle()
                } label: {
                    Text(session.engaged ? "Остановить" : "Включить на TYPEC")
                        .font(.system(size: 14, weight: .semibold)).foregroundStyle(.black)
                        .frame(width: 187, height: 42)
                        .background(session.engaged ? pink : mint, in: Capsule())
                }.buttonStyle(.plain).disabled(session.target == nil && !session.engaged)
                    .opacity(session.target == nil && !session.engaged ? 0.45 : 1)
            }
        }.frame(width: 620).padding(.horizontal, 24).padding(.top, 20).padding(.bottom, 24)
          .background(Color(white: 0.087)).tint(mint).preferredColorScheme(.dark)
    }
}
