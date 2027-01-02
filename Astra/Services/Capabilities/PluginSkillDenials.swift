import ASTRACore

/// The startup pass moves a skill's denied tools into its behavior text. This
/// is the one place that says how, so that a plugin's skill and its folded row
/// can be told to be the same.
enum PluginSkillDenials {
    static func note(_ disallowedTools: [String]) -> String {
        "\nDo NOT use these tools: \(disallowedTools.joined(separator: ", "))."
    }

    /// The text a row of `skill` has after the startup pass.
    static func folded(into skill: PluginSkill) -> String {
        skill.disallowedTools.isEmpty ? skill.behaviorInstructions : skill.behaviorInstructions + note(skill.disallowedTools)
    }
}
