// PhotoCleaner — быстрое удаление фото с iPhone.
// Вставьте этот файл вместо ContentView.swift в новом проекте Xcode (iOS App, SwiftUI).
// Не забудьте добавить в Info ключ "Privacy - Photo Library Usage Description".

import SwiftUI
import Photos
import UIKit

// MARK: - Работа с фотобиблиотекой

@MainActor
final class PhotoLibrary: ObservableObject {
    @Published var assets: [PHAsset] = []
    @Published var status: PHAuthorizationStatus = .notDetermined
    @Published var marked: Set<String> = []   // localIdentifier отмеченных фото

    private let imageManager = PHCachingImageManager()

    func requestAccess() async {
        status = await PHPhotoLibrary.requestAuthorization(for: .readWrite)
        if status == .authorized || status == .limited { load() }
    }

    func load() {
        let options = PHFetchOptions()
        options.sortDescriptors = [NSSortDescriptor(key: "creationDate", ascending: false)]
        let result = PHAsset.fetchAssets(with: .image, options: options)
        var list: [PHAsset] = []
        list.reserveCapacity(result.count)
        result.enumerateObjects { asset, _, _ in list.append(asset) }
        assets = list
    }

    func toggle(_ asset: PHAsset) {
        let id = asset.localIdentifier
        if marked.contains(id) { marked.remove(id) } else { marked.insert(id) }
    }

    /// Удаляет все отмеченные фото одним запросом (одно системное подтверждение).
    /// Возвращает true, если удаление прошло.
    @discardableResult
    func deleteMarked() async -> Bool {
        let ids = Array(marked)
        guard !ids.isEmpty else { return false }
        do {
            try await PHPhotoLibrary.shared().performChanges {
                let toDelete = PHAsset.fetchAssets(withLocalIdentifiers: ids, options: nil)
                PHAssetChangeRequest.deleteAssets(toDelete)
            }
            marked.removeAll()
            load()
            return true
        } catch {
            return false   // пользователь нажал «Не разрешать» или произошла ошибка
        }
    }

    func image(for asset: PHAsset, size: CGSize) async -> UIImage? {
        await withCheckedContinuation { continuation in
            let options = PHImageRequestOptions()
            options.deliveryMode = .highQualityFormat   // колбэк вызывается ровно один раз
            options.resizeMode = .fast
            options.isNetworkAccessAllowed = true       // фото из iCloud
            imageManager.requestImage(for: asset,
                                      targetSize: size,
                                      contentMode: .aspectFill,
                                      options: options) { image, _ in
                continuation.resume(returning: image)
            }
        }
    }
}

// MARK: - Главный экран: сетка

struct ContentView: View {
    @StateObject private var lib = PhotoLibrary()
    @State private var showSwipe = false

    private let columns = [GridItem(.adaptive(minimum: 100), spacing: 2)]

    var body: some View {
        NavigationStack {
            Group {
                switch lib.status {
                case .authorized, .limited:
                    grid
                case .notDetermined:
                    ProgressView()
                default:
                    deniedView
                }
            }
            .navigationTitle("Фото: \(lib.assets.count)")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button {
                        showSwipe = true
                    } label: {
                        Label("Свайп", systemImage: "hand.draw")
                    }
                    .disabled(lib.assets.isEmpty)
                }
                ToolbarItem(placement: .topBarTrailing) {
                    if !lib.marked.isEmpty {
                        Button("Снять выбор") { lib.marked.removeAll() }
                    }
                }
            }
            .safeAreaInset(edge: .bottom) {
                DeleteButton(lib: lib)
            }
            .fullScreenCover(isPresented: $showSwipe) {
                SwipeView(lib: lib)
            }
        }
        .task { await lib.requestAccess() }
    }

    private var grid: some View {
        ScrollView {
            LazyVGrid(columns: columns, spacing: 2) {
                ForEach(lib.assets, id: \.localIdentifier) { asset in
                    let isMarked = lib.marked.contains(asset.localIdentifier)
                    Thumbnail(asset: asset, lib: lib)
                        .overlay {
                            if isMarked { Color.red.opacity(0.35) }
                        }
                        .overlay(alignment: .topTrailing) {
                            if isMarked {
                                Image(systemName: "trash.circle.fill")
                                    .font(.title2)
                                    .foregroundStyle(.white, .red)
                                    .padding(4)
                            }
                        }
                        .contentShape(Rectangle())
                        .onTapGesture { lib.toggle(asset) }
                }
            }
        }
    }

    private var deniedView: some View {
        VStack(spacing: 12) {
            Image(systemName: "photo.badge.exclamationmark")
                .font(.system(size: 48))
            Text("Нет доступа к фото")
                .font(.headline)
            Text("Разрешите доступ в Настройках, чтобы удалять снимки.")
                .multilineTextAlignment(.center)
                .foregroundStyle(.secondary)
            Button("Открыть Настройки") {
                if let url = URL(string: UIApplication.openSettingsURLString) {
                    UIApplication.shared.open(url)
                }
            }
            .buttonStyle(.borderedProminent)
        }
        .padding()
    }
}

// MARK: - Кнопка «Удалить N»

struct DeleteButton: View {
    @ObservedObject var lib: PhotoLibrary
    var onDeleted: (() -> Void)? = nil

    var body: some View {
        if !lib.marked.isEmpty {
            Button(role: .destructive) {
                Task {
                    if await lib.deleteMarked() { onDeleted?() }
                }
            } label: {
                Label("Удалить \(lib.marked.count)", systemImage: "trash")
                    .font(.headline)
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 6)
            }
            .buttonStyle(.borderedProminent)
            .tint(.red)
            .padding(.horizontal)
            .padding(.bottom, 8)
        }
    }
}

// MARK: - Миниатюра

struct Thumbnail: View {
    let asset: PHAsset
    let lib: PhotoLibrary
    @State private var image: UIImage?

    var body: some View {
        Color.gray.opacity(0.15)
            .aspectRatio(1, contentMode: .fit)
            .overlay {
                if let image {
                    Image(uiImage: image)
                        .resizable()
                        .scaledToFill()
                }
            }
            .clipped()
            .task(id: asset.localIdentifier) {
                image = await lib.image(for: asset, size: CGSize(width: 250, height: 250))
            }
    }
}

// MARK: - Режим свайпов: влево — удалить, вправо — оставить

struct SwipeView: View {
    @ObservedObject var lib: PhotoLibrary
    @Environment(\.dismiss) private var dismiss

    @State private var index = 0
    @State private var offset: CGFloat = 0
    @State private var image: UIImage?

    private var current: PHAsset? {
        index < lib.assets.count ? lib.assets[index] : nil
    }

    var body: some View {
        VStack(spacing: 16) {
            HStack {
                Button("Готово") { dismiss() }
                Spacer()
                Text("\(min(index + 1, lib.assets.count)) / \(lib.assets.count)")
                    .monospacedDigit()
                    .foregroundStyle(.secondary)
            }
            .padding(.horizontal)

            if let asset = current {
                ZStack {
                    if let image {
                        Image(uiImage: image)
                            .resizable()
                            .scaledToFit()
                            .clipShape(RoundedRectangle(cornerRadius: 16))
                    } else {
                        ProgressView()
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .overlay(alignment: .top) { stamp }
                .offset(x: offset)
                .rotationEffect(.degrees(Double(offset / 25)))
                .padding(.horizontal)
                .gesture(
                    DragGesture()
                        .onChanged { offset = $0.translation.width }
                        .onEnded { value in
                            if value.translation.width < -120 {
                                decide(delete: true)
                            } else if value.translation.width > 120 {
                                decide(delete: false)
                            } else {
                                withAnimation(.spring) { offset = 0 }
                            }
                        }
                )
                .task(id: asset.localIdentifier) {
                    image = nil
                    image = await lib.image(for: asset, size: CGSize(width: 1200, height: 1200))
                }

                HStack(spacing: 36) {
                    roundButton("trash.fill", .red) { decide(delete: true) }
                    roundButton("arrow.uturn.backward", .gray) { undo() }
                        .disabled(index == 0)
                    roundButton("heart.fill", .green) { decide(delete: false) }
                }
            } else {
                Spacer()
                Image(systemName: "checkmark.circle")
                    .font(.system(size: 56))
                    .foregroundStyle(.green)
                Text("Все фото просмотрены")
                    .font(.headline)
                Spacer()
            }

            DeleteButton(lib: lib) {
                index = 0   // после удаления начинаем просмотр заново с оставшимися фото
            }
        }
        .padding(.vertical)
    }

    @ViewBuilder
    private var stamp: some View {
        if offset < -40 {
            stampLabel("УДАЛИТЬ", .red)
        } else if offset > 40 {
            stampLabel("ОСТАВИТЬ", .green)
        }
    }

    private func stampLabel(_ text: String, _ color: Color) -> some View {
        Text(text)
            .font(.title.bold())
            .foregroundStyle(color)
            .padding(8)
            .overlay(RoundedRectangle(cornerRadius: 8).stroke(color, lineWidth: 3))
            .padding(.top, 24)
    }

    private func roundButton(_ icon: String, _ color: Color, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: icon)
                .font(.title2)
                .foregroundStyle(.white)
                .frame(width: 64, height: 64)
                .background(color, in: Circle())
        }
    }

    private func decide(delete: Bool) {
        guard let asset = current else { return }
        if delete {
            lib.marked.insert(asset.localIdentifier)
        } else {
            lib.marked.remove(asset.localIdentifier)
        }
        offset = 0
        index += 1
    }

    private func undo() {
        guard index > 0 else { return }
        index -= 1
        lib.marked.remove(lib.assets[index].localIdentifier)
        offset = 0
    }
}
