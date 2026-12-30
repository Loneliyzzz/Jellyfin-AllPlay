import AllPlayCore
import SwiftUI

struct ContentView: View {
    @StateObject private var model = TestModel()
    @StateObject private var browser = BonjourBrowser()
    @State private var copied = false

    private var idle: Bool { model.activity == .idle }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    ForEach(browser.tvs) { tv in
                        Button { model.address = tv.host } label: {
                            LabeledContent(tv.name) {
                                if model.address == tv.host { Image(systemName: "checkmark") } else { Text(tv.host) }
                            }
                        }
                    }
                    TextField("IP shown on the TV", text: $model.address)
                        .keyboardType(.numbersAndPunctuation)
                        .autocorrectionDisabled()
                } header: { Text("TV") } footer: {
                    Text("Scan the TV's QR code first. TVs that announce themselves are listed here; otherwise type the IP from the TV's screen.")
                }

                Section {
                    TextField("Paste a Jellyfin video page link", text: $model.link)
                        .keyboardType(.URL)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                } header: { Text("Your server (optional)") } footer: {
                    Text("Checks that the TV can play from your server. Pick a film or an episode longer than 10 minutes, not a series. The report leaves out the address.")
                }

                Section {
                    Button("Run test") {
                        let tv = browser.tvs.first { $0.host == model.address }
                        Task { await model.runTest(txt: tv?.txt ?? [:], ports: tv?.ports ?? []) }
                    }
                    if let message = model.message {
                        HStack {
                            if !idle { ProgressView().padding(.trailing, 4) }
                            Text(message)
                        }
                    }
                }
                .disabled(!idle)

                if let question = model.question {
                    Section("Look at the TV") {
                        Text(question)
                        Button("Yes") { model.reply(true) }
                        Button("No") { model.reply(false) }
                    }
                }

                ForEach([TVProtocol.dlna, .lebo], id: \.self) { proto in
                    if let steps = model.results[proto] {
                        Section(proto.title) {
                            ForEach(Array(steps.enumerated()), id: \.offset) { StepRow(step: $1) }
                        }
                    }
                }

                if !model.lockTests.isEmpty {
                    Section {
                        ForEach(model.lockTests, id: \.proto) { test in
                            Button("10-minute lock test (\(test.proto.title))") {
                                Task { await model.runLockTest(test.proto, test.media) }
                            }
                        }
                    } footer: { Text("Tap start, wait for the video, lock your iPhone, and leave it for 10 minutes. Then open the app and say whether it still plays.") }
                    .disabled(!idle)
                }

                Section {
                    Button(copied ? "Copied" : "Copy report") {
                        UIPasteboard.general.string = model.report
                        copied = true
                    }
                    .disabled(model.report.isEmpty)
                }
            }
            .navigationTitle("AllPlay Test")
            .onAppear { browser.start() }
            .onChange(of: model.activity) { _ in copied = false }
        }
    }
}

private struct StepRow: View {
    let step: StepResult

    var body: some View {
        Label {
            VStack(alignment: .leading) {
                Text(step.name)
                Text(step.detail).font(.footnote).foregroundStyle(.secondary)
            }
        } icon: {
            switch step.outcome {
            case .passed: Image(systemName: "checkmark.circle.fill").foregroundStyle(.green)
            case .failed: Image(systemName: "xmark.circle.fill").foregroundStyle(.red)
            case .skipped: Image(systemName: "minus.circle").foregroundStyle(.secondary)
            }
        }
        .accessibilityValue(step.outcome.rawValue)
    }
}
