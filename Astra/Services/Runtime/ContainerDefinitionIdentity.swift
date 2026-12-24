import Foundation
import ASTRACore

/// Which definition of the project an environment came from, and the choices a
/// person can make about it: the build stage and the connected credentials.
///
/// An environment's ID is `kind:path#digest`, with `@stage` after it when the
/// person chose a stage. The digest changes with the files, and the part before
/// it does not, so a saved environment finds the definition that replaced it.
extension WorkspaceExecutionEnvironment {
    /// The same definition, whatever its files say now.
    var definitionSource: String? {
        guard isProjectDefinition else { return nil }
        guard let mark = id.range(of: "#", options: .backwards) else { return id }
        return String(id[..<mark.lowerBound])
    }

    /// This version of the definition, whatever stage was chosen.
    var definitionID: String {
        guard isProjectDefinition, buildTargetIsChosen == true, let mark = id.range(of: "@", options: .backwards) else { return id }
        return String(id[..<mark.lowerBound])
    }

    /// What the project's files define now for the definition this came from.
    func current(in definitions: [WorkspaceExecutionEnvironment]) -> WorkspaceExecutionEnvironment? {
        guard let source = definitionSource else { return nil }
        return definitions.first { $0.definitionSource == source }
    }

    /// The file that defines the container, as the project names it.
    var definitionFile: String? {
        guard let source = definitionSource, let colon = source.firstIndex(of: ":") else { return nil }
        // A Compose definition's ID also names the service.
        let path = (kind == .dockerCompose ? composeFilePath : nil) ?? String(source[source.index(after: colon)...])
        guard let folder = sourcePath, path.hasPrefix(folder + "/") else { return path }
        return String(path.dropFirst(folder.count + 1))
    }

    /// The definition as its files give it, built at another stage. Nil when it
    /// builds nothing, or for something that is not a stage name.
    func choosing(stage: String?) -> WorkspaceExecutionEnvironment? {
        guard let stage, isProjectDefinition, dockerfilePath != nil, let folder = sourcePath, let context = buildContextPath,
              let fingerprint = configFingerprint, ContainerDefinitionResolver.isStageName(stage) else { return nil }
        guard stage != buildTarget || buildTargetIsChosen == true else { return self }
        var chosen = self
        chosen.id = definitionID + "@" + stage
        chosen.buildTarget = stage
        chosen.buildTargetIsChosen = true
        chosen.imageDigest = nil
        chosen.image = ContainerDefinitionFingerprint.image(
            folder: folder, fingerprint: fingerprint, target: stage, context: context, arguments: buildArguments ?? [:],
            features: featureBuild?.identity
        )
        return chosen
    }

    /// Whether `environment` runs this definition's image, as the files ask
    /// for it or at the stage it says the person chose.
    func givesImage(of environment: WorkspaceExecutionEnvironment) -> Bool {
        image == environment.image || choosing(stage: environment.buildTarget)?.image == environment.image
    }

    /// This definition with what the person chose for the earlier version, as
    /// far as it still applies.
    func keepingChoices(of earlier: WorkspaceExecutionEnvironment) -> WorkspaceExecutionEnvironment {
        // Nothing about it changed, and the saved copy also knows its image.
        if earlier.definitionID == definitionID { return earlier }
        var next = self
        if earlier.buildTargetIsChosen == true, let stage = earlier.buildTarget, buildStages.contains(stage) {
            next = choosing(stage: stage) ?? self
        }
        return next.keepingCredentials(of: earlier)
    }

    func keepingCredentials(of earlier: WorkspaceExecutionEnvironment) -> WorkspaceExecutionEnvironment {
        var next = self
        next.takeCredentialChoices(of: earlier)
        return next
    }

    /// The stages a person can build, in the Dockerfile's order. A last stage
    /// without a name, which a build without a target makes, is "". Reads the
    /// file.
    var buildStages: [String] {
        guard isProjectDefinition, let dockerfilePath,
              let data = ContainerDefinitionResolver.read(dockerfilePath, fileManager: .default),
              let text = String(data: data, encoding: .utf8) else { return [] }
        return ContainerDefinitionResolver.stages(inDockerfile: text)
    }

    /// The image says where the checkout goes, and it has not been asked yet.
    var awaitsImagePath: Bool { kind == .dockerfile && imageDigest == nil }
}

extension ContainerDefinitionResolver {
    static func stages(inDockerfile text: String) -> [String] {
        var stages: [String] = []
        var lastIsUnnamed = false
        for line in text.split(whereSeparator: \.isNewline) {
            let words = line.split(whereSeparator: \.isWhitespace).map(String.init)
            guard words.first?.uppercased() == "FROM" else { continue }
            if let mark = words.firstIndex(where: { $0.uppercased() == "AS" }),
               words.indices.contains(mark + 1), isStageName(words[mark + 1]) {
                stages.append(words[mark + 1])
                lastIsUnnamed = false
            } else {
                lastIsUnnamed = true
            }
        }
        return lastIsUnnamed ? stages + [""] : stages
    }
}
