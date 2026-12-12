// PhotoCleaner — быстрое удаление фото и видео с iPhone.
// Фильтр фото/видео, длительность видео, размер файлов, предпросмотр, режим свайпов.

import SwiftUI
import Photos
import AVKit
import UIKit

// MARK: - Вспомогательное

enum MediaFilter: String, CaseIterable, Identifiable {
    case all = "Все", photos = "Фото", videos = "Видео"
    var id: Self { self }
}

enum SortOrder: String, CaseIterable, Identifiable {
    case newest = "Сначала новые"
    case oldest = "Сначала старые"
    case largest = "Сначала большие"
    var id: Self { self }
}

enum Fmt {
    static func bytes(_ value: Int64) -> String {
        ByteCountFormatter.string(fromByteCount: value, countStyle: .file)
    }

    static func duration(_ seconds: TimeInterval) -> String {
        let total = Int(seconds.rounded())
        let h = total / 3600, m = (total % 3600) / 60, s = total % 60
        return h > 0 ? String(format: "%d:%02d:%02d", h, m, s)
                     : String(format: "%d:%02d", m, s)
    }
}

struct PreviewItem: Identifiable {
    let id: String
}

// MARK: - Работа с фотобиблиотекой

@MainActor
final class PhotoLibrary: ObservableObject {
    @Published private(set) var all: [PHAsset] = []
    @Published private(set) var visible: [PHAsset] = []
    @Published var status: PHAuthorizationStatus = .notDetermined
    @Published var marked: Set<String> = []

    @Published private(set) var sizes: [String: Int64] = [:]
    @Published private(set) var totalBytes: Int64 = 0
    @Published private(set) var sizesReady = false

    @Published var filter: MediaFilter = .all { didSet { rebuild() } }
    @Published var sort: SortOrder = .newest { didSet { rebuild() } }

    private let imageManager = PHCachingImageManager()
    private var sizeGeneration = UUID()

    init() {
        // Звук в видео слышен даже при беззвучном режиме (как в «Фото»)
        try? AVAudioSession.sharedInstance().setCategory(.playback)
    }

    var photoCount: Int { all.lazy.filter { $0.mediaType == .image }.count }
    var videoCount: Int { all.lazy.filter { $0.mediaType == .video }.count }
    var markedBytes: Int64 { marked.reduce(0) { $0 + (sizes[$1] ?? 0) } }

    // Доступ и загрузка

    func requestAccess() async {
        status = await PHPhotoLibrary.requestAuthorization(for: .readWrite)
        reload()
    }

    func reload() {
        guard status == .authorized || status == .limited else { return }
        let result = PHAsset.fetchAssets(with: Self.fetchOptions())
        var list: [PHAsset] = []
        list.reserveCapacity(result.count)
        result.enumerateObjects { asset, _, _ in list.append(asset) }
        all = list

        let ids = Set(list.map(\.localIdentifier))
        marked = marked.intersection(ids)
        sizes = sizes.filter { ids.contains($0.key) }
        totalBytes = sizes.values.reduce(0, +)

        rebuild()
        computeMissingSizes()
    }

    nonisolated static func fetchOptions() -> PHFetchOptions {
        let options = PHFetchOptions()
        options.predicate = NSPredicate(format: "mediaType == %d OR mediaType == %d",
                                        PHAssetMediaType.image.rawValue,
                                        PHAssetMediaType.video.rawValue)
        options.sortDescriptors = [NSSortDescriptor(key: "creationDate", ascending: false)]
        return options
    }

    private func rebuild() {
        var list: [PHAsset]
        switch filter {
        case .all:    list = all
        case .photos: list = all.filter { $0.mediaType == .image }
        case .videos: list = all.filter { $0.mediaType == .video }
        }
        switch sort {
        case .newest:
            break
        case .oldest:
            list.reverse()
        case .largest:
            let s = sizes
            list.sort { (s[$0.localIdentifier] ?? 0) > (s[$1.localIdentifier] ?? 0) }
        }
        visible = list
    }

    // Размеры файлов (считаются в фоне)

    private func computeMissingSizes() {
        let known = Set(sizes.keys)
        let gen = UUID()
        sizeGeneration = gen
        sizesReady = known.count >= all.count
        if sizesReady { return }

        Task.detached(priority: .utility) { [weak self] in
            let result = PHAsset.fetchAssets(with: PhotoLibrary.fetchOptions())
            var batch: [String: Int64] = [:]
            for i in 0..<result.count {
                let asset = result.object(at: i)
                let id = asset.localIdentifier
                if known.contains(id) { continue }
                batch[id] = PhotoLibrary.fileSize(of: asset)
                if batch.count >= 200 {
                    let chunk = batch
                    batch = [:]
                    let keepGoing = await self?.merge(chunk, gen: gen) ?? false
                    if !keepGoing { return }
                }
            }
            await self?.merge(batch, gen: gen, done: true)
        }
    }

    @discardableResult
    private func merge(_ chunk: [String: Int64], gen: UUID, done: Bool = false) -> Bool {
        guard gen == sizeGeneration else { return false }
        sizes.merge(chunk) { _, new in new }
        totalBytes += chunk.values.reduce(0, +)
        if done {
            sizesReady = true
            if sort == .largest { rebuild() }
        }
        return true
    }

    /// Размер всех файлов снимка (оригинал + правки + видео Live Photo).
    nonisolated static func fileSize(of asset: PHAsset) -> Int64 {
        let selector = NSSelectorFromString("fileSize")
        return PHAssetResource.assetResources(for: asset).reduce(Int64(0)) { sum, resource in
            guard resource.responds(to: selector),
                  let number = resource.value(forKey: "fileSize") as? NSNumber else { return sum }
            return sum + number.int64Value
        }
    }

    // Отметки и удаление

    func toggle(_ asset: PHAsset) {
        let id = asset.localIdentifier
        if marked.contains(id) { marked.remove(id) } else { marked.insert(id) }
    }

    /// Удаляет файлы одним запросом (одно системное подтверждение).
    @discardableResult
    func delete(ids: [String]) async -> Bool {
        guard !ids.isEmpty else { return false }
        do {
            try await PHPhotoLibrary.shared().performChanges {
                let toDelete = PHAsset.fetchAssets(withLocalIdentifiers: ids, options: nil)
                PHAssetChangeRequest.deleteAssets(toDelete)
            }
            marked.subtract(ids)
            reload()
            return true
        } catch {
            return false   // пользователь нажал «Не разрешать» или произошла ошибка
        }
    }

    @discardableResult
    func deleteMarked() async -> Bool {
        await delete(ids: Array(marked))
    }

    // Загрузка картинок и видео

    func image(for asset: PHAsset, size: CGSize) async -> UIImage? {
        await withCheckedContinuation { continuation in
            let options = PHImageRequestOptions()
            options.deliveryMode = .highQualityFormat   // колбэк вызывается ровно один раз
            options.resizeMode = .fast
            options.isNetworkAccessAllowed = true       // файлы из iCloud
            imageManager.requestImage(for: asset,
                                      targetSize: size,
                                      contentMode: .aspectFill,
                                      options: options) { image, _ in
                continuation.resume(returning: image)
            }
        }
    }

    func playerItem(for asset: PHAsset) async -> AVPlayerItem? {
        await withCheckedContinuation { continuation in
            let options = PHVideoRequestOptions()
            options.isNetworkAccessAllowed = true
            options.deliveryMode = .automatic
            PHImageManager.default().requestPlayerItem(forVideo: asset, options: options) { item, _ in
                continuation.resume(returning: item)
            }
        }
    }

    // Позиция в режиме свайпов (своя для каждого фильтра и сортировки)

    private var swipeKey: String { "swipe.\(filter.rawValue).\(sort.rawValue)" }

    /// Индекс, с которого продолжать: сразу после последнего просмотренного файла.
    func swipeStartIndex() -> Int {
        let defaults = UserDefaults.standard
        if let lastID = defaults.string(forKey: swipeKey + ".last"),
           let i = visible.firstIndex(where: { $0.localIdentifier == lastID }) {
            return i + 1
        }
        return min(defaults.integer(forKey: swipeKey + ".index"), visible.count)
    }

    func saveSwipe(index: Int) {
        let defaults = UserDefaults.standard
        defaults.set(index, forKey: swipeKey + ".index")
        if index > 0, index - 1 < visible.count {
            defaults.set(visible[index - 1].localIdentifier, forKey: swipeKey + ".last")
        } else {
            defaults.removeObject(forKey: swipeKey + ".last")
        }
    }

    func info(for asset: PHAsset) -> String {
        var parts: [String] = []
        if let date = asset.creationDate {
            parts.append(date.formatted(date: .abbreviated, time: .shortened))
        }
        if asset.mediaType == .video {
            parts.append(Fmt.duration(asset.duration))
        }
        if let size = sizes[asset.localIdentifier] {
            parts.append(Fmt.bytes(size))
        }
        parts.append("\(asset.pixelWidth)×\(asset.pixelHeight)")
        return parts.joined(separator: " · ")
    }
}

// MARK: - Главный экран

struct ContentView: View {
    @StateObject private var lib = PhotoLibrary()
    @Environment(\.scenePhase) private var scenePhase

    @State private var showSwipe = false
    @State private var selecting = false
    @State private var preview: PreviewItem?

    @AppStorage("gridColumns") private var columnCount = 3
    @State private var pinchBase: CGFloat = 1

    private var columns: [GridItem] {
        Array(repeating: GridItem(.flexible(), spacing: 2), count: columnCount)
    }

    /// Размер запрашиваемой миниатюры в пикселях — чем крупнее ячейки, тем чётче.
    private var thumbPixels: CGFloat { max(200, 1200 / CGFloat(columnCount)) }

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
            .navigationTitle(selecting ? "Выберите файлы" : "PhotoCleaner")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button {
                        showSwipe = true
                    } label: {
                        Label("Свайп", systemImage: "hand.draw")
                    }
                    .disabled(lib.visible.isEmpty)
                }
                ToolbarItemGroup(placement: .topBarTrailing) {
                    Menu {
                        Picker("Сортировка", selection: $lib.sort) {
                            ForEach(SortOrder.allCases) { Text($0.rawValue).tag($0) }
                        }
                    } label: {
                        Image(systemName: "arrow.up.arrow.down")
                    }
                    Button(selecting ? "Готово" : "Выбрать") { selecting.toggle() }
                }
            }
            .safeAreaInset(edge: .bottom) {
                DeleteBar(lib: lib)
            }
            .fullScreenCover(isPresented: $showSwipe) {
                SwipeView(lib: lib)
            }
        }
        .task { await lib.requestAccess() }
        .onChange(of: scenePhase) { _, phase in
            if phase == .active { lib.reload() }   // подхватываем новые снимки
        }
    }

    private var grid: some View {
        ScrollView {
            LazyVGrid(columns: columns, spacing: 2) {
                ForEach(lib.visible, id: \.localIdentifier) { asset in
                    Thumbnail(asset: asset,
                              lib: lib,
                              isMarked: lib.marked.contains(asset.localIdentifier),
                              size: lib.sizes[asset.localIdentifier],
                              pixels: thumbPixels,
                              columnCount: columnCount)
                        .onTapGesture {
                            if selecting {
                                lib.toggle(asset)
                            } else {
                                preview = PreviewItem(id: asset.localIdentifier)
                            }
                        }
                }
            }
        }
        // Щипок: развести пальцы — крупнее, свести — мельче (от 1 до 7 в ряду)
        .simultaneousGesture(
            MagnifyGesture()
                .onChanged { value in
                    let ratio = value.magnification / pinchBase
                    if ratio > 1.25, columnCount > 1 {
                        withAnimation(.snappy) { columnCount -= 1 }
                        pinchBase = value.magnification
                    } else if ratio < 0.8, columnCount < 7 {
                        withAnimation(.snappy) { columnCount += 1 }
                        pinchBase = value.magnification
                    }
                }
                .onEnded { _ in pinchBase = 1 }
        )
        .safeAreaInset(edge: .top) { header }
        .fullScreenCover(item: $preview) { item in
            PreviewView(startID: item.id, lib: lib)
        }
    }

    private var header: some View {
        VStack(spacing: 6) {
            Picker("Тип", selection: $lib.filter) {
                ForEach(MediaFilter.allCases) { Text($0.rawValue).tag($0) }
            }
            .pickerStyle(.segmented)

            Text(statsText)
                .font(.footnote)
                .foregroundStyle(.secondary)
                .monospacedDigit()
        }
        .padding(.horizontal)
        .padding(.vertical, 8)
        .background(.bar)
    }

    private var statsText: String {
        let memory = lib.sizesReady
            ? Fmt.bytes(lib.totalBytes)
            : "считаю… \(Fmt.bytes(lib.totalBytes))"
        return "Фото: \(lib.photoCount) · Видео: \(lib.videoCount) · \(memory)"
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

// MARK: - Миниатюра

struct Thumbnail: View {
    let asset: PHAsset
    let lib: PhotoLibrary
    let isMarked: Bool
    let size: Int64?
    var pixels: CGFloat = 250
    var columnCount = 3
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
            .overlay(alignment: .bottom) { infoBar }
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
            .task(id: "\(asset.localIdentifier)|\(Int(pixels))") {
                let loaded = await lib.image(for: asset, size: CGSize(width: pixels, height: pixels))
                if !Task.isCancelled { image = loaded }
            }
    }

    private var infoBar: some View {
        HStack(spacing: 3) {
            if asset.mediaType == .video {
                Image(systemName: "video.fill")
                if columnCount <= 5 {
                    Text(Fmt.duration(asset.duration))
                }
            }
            Spacer(minLength: 0)
            if let size, columnCount <= 4 {
                Text(Fmt.bytes(size))
            }
        }
        .font(.caption2.weight(.semibold))
        .foregroundStyle(.white)
        .lineLimit(1)
        .minimumScaleFactor(0.8)
        .padding(.horizontal, 4)
        .padding(.vertical, 3)
        .background(
            LinearGradient(colors: [.clear, .black.opacity(0.6)],
                           startPoint: .top, endPoint: .bottom)
        )
    }
}

// MARK: - Панель удаления

struct DeleteBar: View {
    @ObservedObject var lib: PhotoLibrary
    var onWillDelete: (() -> Void)? = nil
    var onDeleted: (() -> Void)? = nil

    var body: some View {
        if !lib.marked.isEmpty {
            HStack(spacing: 10) {
                Button {
                    lib.marked.removeAll()
                } label: {
                    Image(systemName: "xmark")
                }
                .buttonStyle(.bordered)

                Button(role: .destructive) {
                    onWillDelete?()
                    Task {
                        if await lib.deleteMarked() { onDeleted?() }
                    }
                } label: {
                    Text("Удалить \(lib.marked.count) · \(Fmt.bytes(lib.markedBytes))")
                        .font(.headline)
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.borderedProminent)
                .tint(.red)
            }
            .controlSize(.large)
            .padding(.horizontal)
            .padding(.bottom, 8)
        }
    }
}

// MARK: - Показ фото или видео

struct MediaView: View {
    let asset: PHAsset
    let lib: PhotoLibrary
    var controls = true     // true — плеер с кнопками, false — автоповтор без кнопок
    var muted = false
    var active = true       // видео играет только у активного файла

    @State private var image: UIImage?
    @State private var player: AVPlayer?
    @State private var loadedID: String?

    var body: some View {
        ZStack {
            if let player {
                if controls {
                    VideoPlayer(player: player)
                } else {
                    PlayerLayerView(player: player)
                }
            } else if let image {
                Image(uiImage: image)
                    .resizable()
                    .scaledToFit()
            } else {
                ProgressView()
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .task(id: "\(asset.localIdentifier)|\(active)") {
            let id = asset.localIdentifier
            if loadedID != id {
                player?.pause()
                player = nil
                image = nil
                loadedID = id
            }

            if image == nil {
                let loaded = await lib.image(for: asset, size: CGSize(width: 1600, height: 1600))
                if Task.isCancelled { return }
                image = loaded
            }

            guard asset.mediaType == .video else { return }
            guard active else {
                player?.pause()
                player = nil
                return
            }
            if player == nil, let item = await lib.playerItem(for: asset) {
                if Task.isCancelled { return }
                let newPlayer = AVPlayer(playerItem: item)
                newPlayer.isMuted = muted
                player = newPlayer
                newPlayer.play()
            }
        }
        .onChange(of: muted) { _, value in
            player?.isMuted = value
        }
        .onReceive(NotificationCenter.default.publisher(for: AVPlayerItem.didPlayToEndTimeNotification)) { note in
            guard !controls, let player,
                  (note.object as? AVPlayerItem) === player.currentItem else { return }
            player.seek(to: .zero)
            player.play()
        }
        .onDisappear { player?.pause() }
    }
}

/// Видео без кнопок и без перехвата касаний (чтобы работали свайпы).
struct PlayerLayerView: UIViewRepresentable {
    let player: AVPlayer

    final class PlayerUIView: UIView {
        override class var layerClass: AnyClass { AVPlayerLayer.self }
        var playerLayer: AVPlayerLayer { layer as! AVPlayerLayer }
    }

    func makeUIView(context: Context) -> PlayerUIView {
        let view = PlayerUIView()
        view.playerLayer.videoGravity = .resizeAspect
        view.playerLayer.player = player
        view.isUserInteractionEnabled = false
        return view
    }

    func updateUIView(_ view: PlayerUIView, context: Context) {
        view.playerLayer.player = player
    }
}

// MARK: - Предпросмотр: листание вверх-вниз

struct PreviewView: View {
    @ObservedObject var lib: PhotoLibrary
    @Environment(\.dismiss) private var dismiss

    private let startID: String
    @State private var currentID: String?

    init(startID: String, lib: PhotoLibrary) {
        self.startID = startID
        _lib = ObservedObject(wrappedValue: lib)
        _currentID = State(initialValue: startID)
    }

    private var currentIndex: Int? {
        guard let currentID else { return nil }
        return lib.visible.firstIndex { $0.localIdentifier == currentID }
    }

    var body: some View {
        let index = currentIndex
        let current = index.map { lib.visible[$0] }
        let isMarked = current.map { lib.marked.contains($0.localIdentifier) } ?? false

        VStack(spacing: 12) {
            HStack(alignment: .top) {
                Button {
                    dismiss()
                } label: {
                    Image(systemName: "xmark")
                        .font(.title3.bold())
                }
                Spacer()
                if let current, let index {
                    VStack(alignment: .trailing, spacing: 2) {
                        Text("\(index + 1) / \(lib.visible.count)")
                            .font(.subheadline.weight(.semibold))
                            .monospacedDigit()
                        Text(lib.info(for: current))
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                            .minimumScaleFactor(0.8)
                    }
                }
            }
            .padding(.horizontal)

            ScrollViewReader { proxy in
                ScrollView(.vertical) {
                    LazyVStack(spacing: 0) {
                        ForEach(lib.visible, id: \.localIdentifier) { asset in
                            MediaView(asset: asset,
                                      lib: lib,
                                      controls: true,
                                      active: asset.localIdentifier == currentID)
                                .containerRelativeFrame([.horizontal, .vertical])
                        }
                    }
                    .scrollTargetLayout()
                }
                .scrollTargetBehavior(.paging)
                .scrollPosition(id: $currentID)
                .scrollIndicators(.hidden)
                .onAppear { proxy.scrollTo(startID, anchor: .top) }
            }

            HStack(spacing: 12) {
                Button {
                    if let current { lib.toggle(current) }
                } label: {
                    Label(isMarked ? "Снять отметку" : "Отметить",
                          systemImage: isMarked ? "checkmark.circle.fill" : "circle")
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.bordered)

                Button(role: .destructive) {
                    deleteCurrent()
                } label: {
                    Label("Удалить", systemImage: "trash")
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.borderedProminent)
                .tint(.red)
            }
            .controlSize(.large)
            .padding(.horizontal)
            .disabled(current == nil)
        }
        .padding(.vertical)
    }

    private func deleteCurrent() {
        guard let i = currentIndex else { return }
        let items = lib.visible
        let id = items[i].localIdentifier
        // После удаления показываем следующий файл (или предыдущий, если это был последний)
        let nextID: String? = i + 1 < items.count ? items[i + 1].localIdentifier
                            : (i > 0 ? items[i - 1].localIdentifier : nil)
        Task {
            guard await lib.delete(ids: [id]) else { return }
            if let nextID {
                currentID = nextID
            } else {
                dismiss()
            }
        }
    }
}

// MARK: - Режим свайпов: влево — удалить, вправо — оставить

struct SwipeView: View {
    @ObservedObject var lib: PhotoLibrary
    @Environment(\.dismiss) private var dismiss

    @State private var index: Int
    @State private var offset: CGFloat = 0
    @State private var muted = true
    @State private var keptBefore = 0

    init(lib: PhotoLibrary) {
        _lib = ObservedObject(wrappedValue: lib)
        _index = State(initialValue: lib.swipeStartIndex())   // продолжаем с того же места
    }

    private var items: [PHAsset] { lib.visible }
    private var current: PHAsset? { index < items.count ? items[index] : nil }

    var body: some View {
        VStack(spacing: 12) {
            HStack(spacing: 16) {
                Button("Готово") { dismiss() }
                Spacer()
                if current?.mediaType == .video {
                    Button {
                        muted.toggle()
                    } label: {
                        Image(systemName: muted ? "speaker.slash.fill" : "speaker.wave.2.fill")
                    }
                }
                Text("\(min(index + 1, items.count)) / \(items.count)")
                    .monospacedDigit()
                    .foregroundStyle(.secondary)
            }
            .padding(.horizontal)

            if let asset = current {
                Text(lib.info(for: asset))
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .minimumScaleFactor(0.8)
                    .padding(.horizontal)

                MediaView(asset: asset, lib: lib, controls: false, muted: muted)
                    .overlay(alignment: .top) { stamp }
                    .offset(x: offset)
                    .rotationEffect(.degrees(Double(offset / 25)))
                    .padding(.horizontal)
                    .contentShape(Rectangle())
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
                Text("Всё просмотрено")
                    .font(.headline)
                Button("Начать сначала") {
                    index = 0
                    lib.saveSwipe(index: 0)
                }
                .buttonStyle(.bordered)
                .disabled(items.isEmpty)
                Spacer()
            }

            DeleteBar(lib: lib,
                      onWillDelete: {
                          // Сколько уже просмотренных файлов останется после удаления
                          keptBefore = items.prefix(index)
                              .filter { !lib.marked.contains($0.localIdentifier) }
                              .count
                      },
                      onDeleted: {
                          index = keptBefore
                          lib.saveSwipe(index: index)
                      })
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
            .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 8))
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
        lib.saveSwipe(index: index)
    }

    private func undo() {
        guard index > 0 else { return }
        index -= 1
        lib.marked.remove(items[index].localIdentifier)
        offset = 0
        lib.saveSwipe(index: index)
    }
}
