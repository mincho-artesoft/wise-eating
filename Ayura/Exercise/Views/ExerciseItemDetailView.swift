import SwiftUI
import SwiftData
import AVKit

struct ExerciseItemDetailView: View {
    // MARK: - Managers and Environment
    @ObservedObject private var effectManager = EffectManager.shared
    @ObservedObject private var catalogPreferences = CatalogPreferenceStore.shared
    @Environment(\.modelContext) private var modelContext
    @State private var isBannerAdLoaded: Bool = false
    @State private var isShowingFullScreenImage = false
    // MARK: - Input
    let item: ExerciseItem
    let profile: Profile?
    let onDismiss: () -> Void
    
    // MARK: - UI State
    @State private var selectedImageData: Data?
    @State private var mainUIImage: UIImage?
    @State private var showThumbnails = false
    @State private var isShowingLinkedNodes = false
    // +++ НАЧАЛО НА ПРОМЯНАТА (1/5) +++
    @State private var nodeToEdit: Node? = nil
    // +++ КРАЙ НА ПРОМЯНАТА (1/5) +++
    
    // MARK: - Computed Properties for data display
    private var galleryImages: [Data] {
        var images = [Data]()
        if let mainPhotoData = item.photo {
            images.append(mainPhotoData)
        }
        if let galleryItems = item.gallery {
            let mainPhotoAsNSData = item.photo as NSData?
            for galleryPhoto in galleryItems {
                if mainPhotoAsNSData == nil || galleryPhoto.data as NSData != mainPhotoAsNSData {
                    images.append(galleryPhoto.data)
                }
            }
        }
        return images
    }
    
    private var caloriesBurnedPer30Minutes: Double? {
        guard let profile = profile, let met = item.metValue else { return nil }
        let cpm = (met * 3.5 * profile.weight) / 200.0 // Calories per minute
        return cpm * 30.0
    }
    
    private var videoURL: URL? {
        guard let urlString = item.videoURL, let url = URL(string: urlString) else {
            return nil
        }
        if urlString.contains("youtube.com") || urlString.contains("youtu.be") || urlString.contains("vimeo.com") {
            return url
        }
        return nil
    }
    
    // MARK: - Body
    var body: some View {
        ZStack {
            VStack(spacing: 0) {
                customToolbar
                    .padding(.horizontal)
                
                ScrollView(showsIndicators: false) {
                    if mainUIImage != nil {
                        mainImageSection
                            .padding(.horizontal)
                            .padding(.top, 5)
                        
                        thumbnailGallery
                    } else {
                        noImageInfoSection
                            .padding(.top, 5)
                            .padding(.horizontal)
                    }
                    
                    VStack(alignment: .leading, spacing: 24) {
                        textInfoSection
                        exercisePracticeDetailsSection
                        ayurvedaDetailsSection
                        workoutYogaSection
                        bannerAdSection
                            .frame(height: isBannerAdLoaded ? 120 : 0)
                        workoutExercisesSection
                        muscleGroupSection
                        videoSection
                    }
                    .padding()
                    
                    Spacer(minLength: 150)
                }
                .mask(
                    LinearGradient(
                        gradient: Gradient(stops: [
                            .init(color: .clear, location: 0),
                            .init(color: effectManager.currentGlobalAccentColor, location: 0.01),
                            .init(color: effectManager.currentGlobalAccentColor, location: 0.9),
                            .init(color: .clear, location: 0.95)
                        ]),
                        startPoint: .top,
                        endPoint: .bottom
                    )
                )
            }
            .background(ThemeBackgroundView().ignoresSafeArea())
            .opacity(isShowingLinkedNodes ? 0 : 1)
            .allowsHitTesting(!isShowingLinkedNodes)
            
            if isShowingLinkedNodes {
                linkedNodesView
                    .transition(.asymmetric(insertion: .move(edge: .trailing), removal: .move(edge: .leading)))
                    .zIndex(5)
            }
            
            // +++ НАЧАЛО НА ПРОМЯНАТА (2/5) +++
            if let node = nodeToEdit, let profile = profile {
                NodeEditorView(profile: profile, node: node) {
                    withAnimation {
                        nodeToEdit = nil
                    }
                }
                .transition(.asymmetric(insertion: .move(edge: .trailing), removal: .move(edge: .leading)))
                .zIndex(10)
            }
            // +++ КРАЙ НА ПРОМЯНАТА (2/5) +++
        }
        .onAppear {
            if selectedImageData == nil { selectedImageData = item.photo }
            if !showThumbnails {
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) {
                    self.showThumbnails = true
                }
            }
            if mainUIImage == nil {
                mainUIImage = item.exerciseImage(
                    preferredVariants: ["1024", "480"]
                )
            }
        }
        .task(id: selectedImageData) {
            await loadImage(data: selectedImageData)
        }
        .fullScreenCover(isPresented: $isShowingFullScreenImage) {
            if let image = mainUIImage {
                FullscreenImageView(image: image) {
                    isShowingFullScreenImage = false
                }
            } else {
                Color.black.ignoresSafeArea()
            }
        }
    }
    
    private var customToolbar: some View {
        let isFavorite = item.effectiveIsFavorite
        return HStack {
            HStack{
                Button { onDismiss() } label: { HStack { Text("Cancel") } }
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 5)
            .glassCardStyle(cornerRadius: 20)
            
            Spacer()
            
            Text("Exercise Details").font(.headline)
            
            Spacer()
            
            if (item.nodes?.count ?? 0) > 0 {
                Button {
                    withAnimation { isShowingLinkedNodes = true }
                } label: {
                    Image(systemName: "list.clipboard")
                        .font(.title2)
                        .frame(width: 28, height: 28)
                }
            }
            
            Button {
                do {
                    try item.setEffectiveFavorite(!isFavorite, context: modelContext)
                    NotificationCenter.default.post(
                        name: .exerciseFavoriteToggled,
                        object: item
                    )
                } catch {
                    print("❌ Failed to save exercise favorite: \(error)")
                }
            } label: {
                Image(systemName: isFavorite ? "star.fill" : "star")
                    .foregroundStyle(.yellow)
                    .font(.title2)
                    .frame(width: 28, height: 28)
            }
        }
        .foregroundColor(effectManager.currentGlobalAccentColor)
        .animation(.spring(), value: catalogPreferences.revision)
    }
    
    @ViewBuilder
    private var mainImageSection: some View {
        if let image = mainUIImage {
            // Archive frames are 1024x1024. A full-width 250pt box is about 1.56:1,
            // so .fill cropped roughly a third of the height off a square image and
            // cut off heads and feet. A square container with .fit shows the whole
            // pose. User photos of other ratios letterbox rather than lose limbs.
            Color.clear
                .aspectRatio(1, contentMode: .fit)
                .overlay(
                    Image(uiImage: image)
                        .resizable()
                        .aspectRatio(contentMode: .fit)
                )
                .clipped()
                .glassCardStyle(cornerRadius: 20)
                .transition(.opacity.animation(.easeInOut))
                .onTapGesture {
                    // 👇 Показваме снимката на цял екран
                    isShowingFullScreenImage = true
                }
        } else {
            Rectangle()
                .fill(effectManager.currentGlobalAccentColor.opacity(0.8))
                .overlay(
                    ProgressView()
                        .opacity(selectedImageData != nil ? 1 : 0)
                )
                // Square, matching the loaded state, so the layout does not jump.
                .aspectRatio(1, contentMode: .fit)
                .clipped()
                .glassCardStyle(cornerRadius: 20)
        }
    }
    
    
    private func loadImage(data: Data?) async {
        if mainUIImage == nil,
           let fallback = item.exerciseImage(
               preferredVariants: ["1024", "480"]
           ) {
            await MainActor.run {
                mainUIImage = fallback
            }
        }

        if let data, !data.isEmpty {
            let image = await Task.detached(priority: .userInitiated) {
                UIImage(data: data)
            }.value
            if let image, !Task.isCancelled {
                await MainActor.run {
                    mainUIImage = image
                }
            }
        }
    }
    
    @ViewBuilder
    private var thumbnailGallery: some View {
        if showThumbnails {
            let allImages = galleryImages
            if allImages.count > 1 {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 12) {
                        ForEach(allImages, id: \.self) { imageData in
                            AsyncImageView(imageData: imageData, contentMode: .fill) {
                                Rectangle()
                                    .fill(effectManager.currentGlobalAccentColor.opacity(0.8))
                                    .overlay(ProgressView())
                            }
                            .glassCardStyle(cornerRadius: 20)
                            .frame(width: 70, height: 70)
                            .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                            .overlay(
                                RoundedRectangle(cornerRadius: 10, style: .continuous)
                                    .stroke(selectedImageData == imageData ? effectManager.currentGlobalAccentColor : Color.clear, lineWidth: 2))
                            .onTapGesture { if selectedImageData != imageData { selectedImageData = imageData } }
                        }
                    }
                    .padding(.horizontal)
                    .padding(.vertical, 10)
                }
                .transition(.opacity.animation(.easeInOut))
            }
        } else {
            Color.clear.frame(height: 94)
        }
    }
    
    @ViewBuilder
    private var noImageInfoSection: some View {
        ZStack {
            let color = effectManager.isLightRowTextColor ? Color.black.opacity(0.8) : Color.white.opacity(0.8)
            Color(color).opacity(0)
            
            HStack(spacing: 24) {
                if let met = item.metValue {
                    VStack(spacing: 4) {
                        Label { Text("Intensity") } icon: {
                            Image(systemName: "bolt.heart.fill").foregroundColor(.red)
                        }
                        .font(.subheadline)
                        .foregroundColor(effectManager.currentGlobalAccentColor.opacity(0.8))
                        Text("\(met.clean) METs").font(.title.weight(.bold))
                            .foregroundColor(effectManager.currentGlobalAccentColor)
                    }
                }
                if let calories = caloriesBurnedPer30Minutes {
                    VStack(spacing: 4) {
                        Label { Text("Burn (30 min)") } icon: {
                            Image(systemName: "flame.fill").foregroundColor(.orange)
                        }
                        .font(.subheadline)
                        .foregroundColor(effectManager.currentGlobalAccentColor.opacity(0.8))
                        Text("\(calories, specifier: "%.0f") kcal")
                            .font(.title.weight(.bold))
                            .foregroundColor(effectManager.currentGlobalAccentColor)
                    }
                }
                if item.minimalAgeMonths > 0 {
                    VStack(spacing: 4) {
                        Label { Text("Min. Age") } icon: {
                            Image(systemName: "person.badge.clock.fill")
                                .symbolRenderingMode(.hierarchical)
                        }
                        .font(.subheadline)
                        .foregroundColor(effectManager.currentGlobalAccentColor.opacity(0.8))
                        
                        Text("\(item.minimalAgeMonths) mo")
                            .font(.title.weight(.bold))
                            .foregroundColor(effectManager.currentGlobalAccentColor)
                    }
                }
            }
        }
        .glassCardStyle(cornerRadius: 20)
        .frame(height: 250)
    }
    
    private var textInfoSection: some View {
        VStack(spacing: 16) {
            Text(item.displayName)
                .font(.largeTitle.weight(.bold))
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
                .padding(.top, mainUIImage != nil ? 0 : 16)
                .foregroundStyle(effectManager.currentGlobalAccentColor)

            if let desc = item.displayDescription {
                Text(desc)
                    .font(.callout)
                    .foregroundColor(effectManager.currentGlobalAccentColor.opacity(0.8))
                    .multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true)
            }
            
            if mainUIImage != nil {
                summaryInfoRow
            }

        }
        .frame(maxWidth: .infinity)
    }

    @ViewBuilder
    private var exercisePracticeDetailsSection: some View {
        if !item.isWorkout {
            ExercisePracticeDetailSection(item: item)
        }
    }
    
    private var summaryInfoRow: some View {
        HStack(spacing: 24) {
            if let met = item.metValue {
                VStack(spacing: 2) {
                    Label { Text("Intensity") } icon: {
                        Image(systemName: "bolt.heart.fill").foregroundColor(.red)
                    }
                    .font(.caption)
                    .foregroundColor(effectManager.currentGlobalAccentColor.opacity(0.8))
                    Text("\(met.clean) METs")
                        .font(.headline)
                        .foregroundColor(effectManager.currentGlobalAccentColor)
                }
            }
            if let calories = caloriesBurnedPer30Minutes {
                VStack(spacing: 2) {
                    Label { Text("Burn (30 min)") } icon: { Image(systemName: "flame.fill").foregroundColor(.orange) }
                        .font(.caption)
                        .foregroundColor(effectManager.currentGlobalAccentColor.opacity(0.8))
                    Text("\(calories, specifier: "%.0f") kcal")
                        .font(.headline)
                        .foregroundColor(effectManager.currentGlobalAccentColor)
                }
            }
            if item.minimalAgeMonths > 0 {
                VStack(spacing: 2) {
                    Label { Text("Min. Age") } icon: {
                        Image(systemName: "person.badge.clock.fill")
                            .symbolRenderingMode(.hierarchical)
                    }
                    .font(.caption)
                    .foregroundColor(effectManager.currentGlobalAccentColor.opacity(0.8))
                    
                    Text("\(item.minimalAgeMonths) mo")
                        .font(.headline)
                        .foregroundColor(effectManager.currentGlobalAccentColor)
                }
            }
        }
        .frame(maxWidth: .infinity).padding(.top, 10)
    }
    
    @ViewBuilder
    private var workoutExercisesSection: some View {
        if item.isWorkout, let exercises = item.exercises, !exercises.isEmpty {
            SectionView(title: String(localized: "Exercises in this Workout")) {
                VStack(alignment: .leading, spacing: 10) {
                    ForEach(exercises) { link in
                        if let exercise = link.exercise {
                            VStack(alignment: .leading, spacing: 8) {
                                HStack {
                                    ExerciseThumbnailView(
                                        item: exercise,
                                        size: 44,
                                        cornerRadius: 10
                                    )
                                    Text(exercise.displayName)
                                        .foregroundColor(effectManager.currentGlobalAccentColor)
                                    Spacer()
                                    Text("\(link.durationSeconds.clean) sec")
                                        .foregroundColor(effectManager.currentGlobalAccentColor.opacity(0.8))
                                }

                                if exercise.hasYogaPracticeMetadata {
                                    DisclosureGroup {
                                        VStack(alignment: .leading, spacing: 14) {
                                            ExercisePracticeDetailSection(item: exercise)
                                            ExerciseAyurvedaDetailSection(
                                                item: exercise,
                                                usesCard: false
                                            )
                                        }
                                        .padding(.top, 10)
                                    } label: {
                                        Label("Exercise details", systemImage: "figure.yoga")
                                            .font(.caption.weight(.semibold))
                                            .foregroundStyle(
                                                effectManager.currentGlobalAccentColor.opacity(0.82)
                                            )
                                    }
                                }
                            }
                            .font(.subheadline)
                            if link.id != exercises.last?.id {
                                Divider().background(effectManager.currentGlobalAccentColor.opacity(0.2))
                            }
                        }
                    }
                }
            }
            .padding()
            .glassCardStyle(cornerRadius: 20)
        }
    }
    
    private var muscleGroupSection: some View {
        let items = item.muscleGroups.map { StaticTag(label: $0.displayName, color: .purple) }
        return tagSectionView(title: String(localized: "Primary Muscles"), tags: items)
    }

    @ViewBuilder
    private var ayurvedaDetailsSection: some View {
        if !item.isWorkout {
            ExerciseAyurvedaDetailSection(item: item)
        }
    }

    @ViewBuilder
    private var workoutYogaSection: some View {
        if item.isWorkout, let exercises = item.exercises {
            YogaWorkoutAyurvedaSection(
                entries: exercises.compactMap { link in
                    guard let exercise = link.exercise else { return nil }
                    return YogaWorkoutExerciseEntry(
                        exercise: exercise,
                        durationSeconds: link.durationSeconds
                    )
                },
                manualDosha: item.dosha
            )
        }
    }
    
    @ViewBuilder
    private var videoSection: some View {
        if let url = videoURL {
            SectionView(title: String(localized: "Video Tutorial")) {
                VideoPlayer(player: AVPlayer(url: url))
                    .frame(height: 200)
                    .clipShape(RoundedRectangle(cornerRadius: 15))
            }
            .padding()
            .glassCardStyle(cornerRadius: 20)
        }
    }
    
    // +++ НАЧАЛО НА ПРОМЯНАТА (4/5) +++
    @ViewBuilder
    private var linkedNodesView: some View {
        let linkedNodes = item.nodes?.sorted { $0.date > $1.date } ?? []
        
        VStack(spacing: 0) {
            HStack {
                Button(action: {
                    withAnimation { isShowingLinkedNodes = false }
                }) {
                    HStack {
                        Image(systemName: "chevron.backward")
                        Text("Back")
                    }
                }
                .padding(.horizontal, 10).padding(.vertical, 5)
                .glassCardStyle(cornerRadius: 20)
                
                Spacer()
                Text("Linked Notes")
                    .font(.headline)
                Spacer()
                
                Button("Back") {}.hidden()
                    .padding(.horizontal, 10).padding(.vertical, 5)
            }
            .foregroundColor(effectManager.currentGlobalAccentColor)
            .padding()
            
            if linkedNodes.isEmpty {
                ContentUnavailableView(
                    "No Linked Notes",
                    systemImage: "note.text.badge.plus",
                    description: Text("You haven't linked this exercise to any notes yet.")
                )
                .foregroundStyle(effectManager.currentGlobalAccentColor.opacity(0.8))
                .frame(maxHeight: .infinity)
            } else {
                ScrollView(showsIndicators: false) {
                    VStack(spacing: 12) {
                        ForEach(linkedNodes) { node in
                            // +++ НАЧАЛО НА ПРОМЯНАТА (5/5) +++
                            Button(action: {
                                withAnimation(.easeInOut) {
                                    nodeToEdit = node
                                }
                            }) {
                                NodeRowView(node: node)
                            }
                            .buttonStyle(.plain)
                            // +++ КРАЙ НА ПРОМЯНАТА (5/5) +++
                        }
                    }
                    .padding()
                    
                    Spacer(minLength: 150)
                }
                .mask(
                    LinearGradient(
                        gradient: Gradient(stops: [
                            .init(color: .clear, location: 0),
                            .init(color: effectManager.currentGlobalAccentColor, location: 0.01),
                            .init(color: effectManager.currentGlobalAccentColor, location: 0.9),
                            .init(color: .clear, location: 0.95)
                        ]),
                        startPoint: .top,
                        endPoint: .bottom
                    )
                )
            }
        }
    }
    // +++ КРАЙ НА ПРОМЯНАТА (4/5) +++
    
    @ViewBuilder
    private func tagSectionView(title: String, tags: [StaticTag]) -> some View {
        if !tags.isEmpty {
            SectionView(title: title) {
                CustomFlowLayout(horizontalSpacing: 8, verticalSpacing: 8) {
                    ForEach(tags) { tag in
                        StaticTagView(label: tag.label, color: tag.color)
                    }
                }
            }
            .padding()
            .glassCardStyle(cornerRadius: 20)
        }
    }
    
    @ViewBuilder
    private var bannerAdSection: some View {
        // Показваме банер само за free (Base) потребители
        if AdsConfiguration.shouldShowAds {
            BannerAdView(adsBool: $isBannerAdLoaded, bucket: .large)
                .frame(height: 120)
                .opacity(isBannerAdLoaded ? 1 : 0)
                .animation(.easeInOut(duration: 0.25), value: isBannerAdLoaded)
                .padding(.horizontal)
        }
    }
}

fileprivate struct AsyncImageView<Placeholder: View>: View {
    let imageData: Data?
    let contentMode: ContentMode
    let placeholder: Placeholder
    @State private var uiImage: UIImage?
    init(imageData: Data?, contentMode: ContentMode = .fill, @ViewBuilder placeholder: () -> Placeholder) {
        self.imageData = imageData
        self.contentMode = contentMode
        self.placeholder = placeholder()
    }
    var body: some View {
        Group {
            if let image = uiImage { Image(uiImage: image).resizable().aspectRatio(contentMode: contentMode) } else { placeholder }
        }
        .task(id: imageData) { await loadImage() }
    }
    private func loadImage() async {
        guard let data = imageData, !data.isEmpty else { if !Task.isCancelled { await MainActor.run { uiImage = nil } }; return }
        let image = await Task.detached(priority: .userInitiated) { UIImage(data: data) }.value
        if !Task.isCancelled { await MainActor.run { uiImage = image } }
    }
}

fileprivate struct SectionView<Content: View>: View {
    @ObservedObject private var effectManager = EffectManager.shared
    let title: String
    @ViewBuilder let content: () -> Content
    
    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(title)
                .font(.title2.weight(.semibold))
                .foregroundStyle(effectManager.currentGlobalAccentColor)
            content()
        }
    }
}

fileprivate struct NutrientChipView: View {
    @ObservedObject private var effectManager = EffectManager.shared

    let name: String, value: Double, unit: String; var color: Color?
    private func autoScale(_ value: Double, unit: String) -> (Double, String) {
        var v = value, u = unit.lowercased()
        while v >= 1000 {
            switch u {
            case "ng": v /= 1000; u = "µg"; case "µg", "mcg": v /= 1000; u = "mg"; case "mg": v /= 1000; u = "g"; default: return (v, unit)
            }
        }
        return (v, u == unit.lowercased() ? unit : u)
    }
    var body: some View {
        let (scaled, finalUnit) = autoScale(value, unit: unit)
        HStack(spacing: 4) {
            Text(name)
                .font(.caption)
                .foregroundColor(effectManager.currentGlobalAccentColor)
            Text("\(scaled.clean) \(finalUnit)")
                .font(.caption.weight(.semibold))
                .foregroundColor(effectManager.currentGlobalAccentColor)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 5)
        .background(color?.opacity(0.4) ?? effectManager.currentGlobalAccentColor.opacity(0.2))
        .clipShape(Capsule())
    }
}

fileprivate struct StaticTag: Identifiable { var id = UUID(); let label: String, color: Color }

fileprivate struct StaticTagView: View {
    @ObservedObject private var effectManager = EffectManager.shared
    let label: String, color: Color
    var body: some View {
        Text(label)
            .font(.caption)
            .fontWeight(.medium)
            .padding(.horizontal, 10)
            .padding(.vertical, 5)
            .background(color.opacity(0.2))
            .foregroundColor(effectManager.currentGlobalAccentColor)
            .clipShape(Capsule())
    }
}
