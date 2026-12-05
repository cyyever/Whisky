//
//  ProgramView.swift
//  Whisky
//
//  This file is part of Whisky.
//
//  Whisky is free software: you can redistribute it and/or modify it under the terms
//  of the GNU General Public License as published by the Free Software Foundation,
//  either version 3 of the License, or (at your option) any later version.
//
//  Whisky is distributed in the hope that it will be useful, but WITHOUT ANY WARRANTY;
//  without even the implied warranty of MERCHANTABILITY or FITNESS FOR A PARTICULAR PURPOSE.
//  See the GNU General Public License for more details.
//
//  You should have received a copy of the GNU General Public License along with Whisky.
//  If not, see https://www.gnu.org/licenses/.
//

import SwiftUI

struct ProgramView: View {
    @ObservedObject var program: Program
    @ObservedObject var bottle: Bottle
    @Environment(\.colorScheme) private var colorScheme
    @State private var cachedIconImage: Image?
    @AppStorage("configSectionExapnded") private var configSectionExpanded: Bool = true
    @AppStorage("envArgsSectionExpanded") private var envArgsSectionExpanded: Bool = true

    private var isLaunching: Bool {
        bottle.isLaunching(program.url)
    }

    private var isRunning: Bool {
        !isLaunching && bottle.isRunning(program.url)
    }

    var body: some View {
        Form {
            Section("program.config", isExpanded: $configSectionExpanded) {
                Picker("locale.title", selection: $program.settings.locale) {
                    ForEach(Locales.allCases, id: \.self) { locale in
                        Text(locale.pretty()).id(locale)
                    }
                }
                .listRowBackground(FlagonTheme.cardFill(for: colorScheme))

                Picker("Frame Rate Limit", selection: $program.settings.frameRateLimit) {
                    ForEach(FrameRateLimit.allCases, id: \.self) { limit in
                        Text(limit.pretty()).id(limit)
                    }
                }
                .listRowBackground(FlagonTheme.cardFill(for: colorScheme))
            }
            EnvironmentArgView(program: program, isExpanded: $envArgsSectionExpanded)
                .listRowBackground(FlagonTheme.cardFill(for: colorScheme))
        }
        .scrollContentBackground(.hidden)
        .background(FlagonCanvasBackground())
        .toolbar {
            if let image = cachedIconImage {
                ToolbarItem(id: "ProgramViewIcon", placement: .navigation) {
                    image
                        .resizable()
                        .frame(width: 24, height: 24)
                        .padding(.trailing, 4)
                }
            }
            ToolbarItem(placement: .primaryAction) {
                if isLaunching {
                    HStack(spacing: 5) {
                        WineDropletIndicator(size: 18)
                        Text("\(Int((bottle.launchingProgress * 100).rounded()))%")
                            .font(.system(size: 11, weight: .semibold, design: .monospaced))
                            .foregroundStyle(FlagonTheme.gold(for: colorScheme))
                    }
                    .padding(.horizontal, 6)
                } else if isRunning {
                    Button(role: .destructive) {
                        try? Wine.killBottle(bottle: bottle)
                        bottle.updateRunningPrograms([])
                    } label: {
                        Label("Stop", systemImage: "stop.fill")
                    }
                } else {
                    Button {
                        program.run()
                    } label: {
                        Label("button.run", systemImage: "play.fill")
                    }
                }
            }
        }
        .toolbarBackground(.hidden, for: .windowToolbar)
        .navigationTitle(program.name)
        .formStyle(.grouped)
        .animation(.whiskyDefault, value: configSectionExpanded)
        .animation(.whiskyDefault, value: envArgsSectionExpanded)
        .task {
            if let fetchedImage = program.peFile?.bestIcon() { self.cachedIconImage = Image(nsImage: fetchedImage) }
        }
    }
}
