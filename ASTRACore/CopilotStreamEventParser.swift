import Foundation

public enum CopilotStreamEventParser {
    /// Marks the frame that actually ends a Copilot run — the result/usage
    /// envelope. An `assistant.message` does not: Copilot emits one per
    /// assistant message, and a model that narrates what it is about to do
    /// produces one long before the answer exists.
    static let resultFrameControlType = "astra.copilot.result"

    /// Legacy result envelopes may finish the turn without a native session receipt.
    public static func hasResultPayload(_ object: [String: Any]) -> Bool {
        guard object["type"] as? String == "result" else { return false }
        if let code = object["exitCode"] { return ProviderUsageArithmetic.reportedCount(code) != nil }
        return textValue(in: object) != nil || object["usage"] is [String: Any]
            || payloadObject(in: object)?["usage"] is [String: Any]
    }

    public static func parse(line: String) -> ParsedEvent? {
        parseAll(line: line).first
    }

    public static func parseAll(line: String) -> [ParsedEvent] {
        let events = parseAgentEvents(line: line)
        let stats = events.compactMap { event -> (Int, Int, Double?, Int?, Int?)? in
            if case .stats(let input, let output, let cost, let duration, let turns) = event {
                return (input, output, cost, duration, turns)
            }
            return nil
        }.first
        var hasCompletion = false
        var completionSummary: String?
        for event in events {
            if case .completed(let summary) = event {
                hasCompletion = true
                completionSummary = summary
                break
            }
        }
        let isResultFrame = events.contains { event in
            if case .control(let type) = event { type == resultFrameControlType } else { false }
        }

        var parsed: [ParsedEvent] = []
        var emittedMergedResult = false
        for event in events {
            switch event {
            case .control(let type) where type == resultFrameControlType:
                // The result frame carried no usage to merge with, so this is
                // what tells the monitor the run is over.
                guard !emittedMergedResult else { continue }
                parsed.append(.result(
                    text: completionSummary,
                    costUSD: nil,
                    totalInputTokens: 0,
                    totalOutputTokens: 0,
                    durationMs: nil,
                    numTurns: nil,
                    isError: false
                ))
                emittedMergedResult = true
            case .control(let type):
                parsed.append(.control(type: type))
            case .stats where isResultFrame && hasCompletion:
                if let stats, !emittedMergedResult {
                    if stats.0 == 0 && stats.1 == 0 { parsed.append(.usage(totalInputTokens: 0, totalOutputTokens: 0)) }
                    parsed.append(.result(
                        text: completionSummary,
                        costUSD: stats.2,
                        totalInputTokens: stats.0,
                        totalOutputTokens: stats.1,
                        durationMs: stats.3,
                        numTurns: stats.4,
                        isError: false
                    ))
                    emittedMergedResult = true
                }
            case .completed(let summary):
                // Never terminal on its own. On a result frame the branches
                // above already carry this text; anywhere else it is an
                // assistant message mid-run, which is visible progress. Calling
                // those terminal started the monitor's terminal-progress kill
                // countdown on a narration, so a run whose remaining work
                // outlasted the grace window was terminated mid-flight and
                // still reported as a clean completion.
                guard !isResultFrame, stats == nil else { continue }
                guard let summary, !summary.isEmpty else { continue }
                parsed.append(.text(text: summary))
            default:
                if let parsedEvent = parsedEvent(from: event) {
                    parsed.append(withArgumentsFingerprint(parsedEvent, line: line))
                }
            }
        }
        return parsed
    }

    /// A tool call reaches the monitor as a one-line summary, which for edit,
    /// view and create is only the path. The fingerprint of the raw arguments
    /// lets the repetition breaker tell different edits to one file apart while
    /// still seeing identical calls as identical.
    private static func withArgumentsFingerprint(_ event: ParsedEvent, line: String) -> ParsedEvent {
        guard case .toolUse(let name, let id, let summaryInput) = event,
              var input = summaryInput,
              let data = line.trimmingCharacters(in: .whitespacesAndNewlines).data(using: .utf8),
              let object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let arguments = object["input"] ?? object["arguments"] ?? object["args"]
                ?? payloadObject(in: object).flatMap({ $0["input"] ?? $0["arguments"] ?? $0["args"] })
        else { return event }
        input[ToolInputFingerprint.key] = ToolInputFingerprint.of(arguments)
        return .toolUse(name: name, id: id, input: input)
    }

    public static func parsePlainText(line: String, appendingNewline: Bool = false) -> [ParsedEvent] {
        parsePlainTextAgentEvents(line: line, appendingNewline: appendingNewline)
            .compactMap(parsedEvent(from:))
    }

    public static func parsePlainTextAgentEvents(line: String, appendingNewline: Bool = false) -> [AgentEvent] {
        let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return [] }
        if let prompt = plainTextPermissionPrompt(line: trimmed) {
            return [.permissionRequested(tool: prompt.tool, reason: prompt.reason)]
        }
        return [.text(text: appendingNewline ? line + "\n" : trimmed)]
    }

    public static func isBlockingPlainTextPermissionPrompt(line: String) -> Bool {
        plainTextPermissionPrompt(line: line.trimmingCharacters(in: .whitespacesAndNewlines))?.isBlocking == true
    }

    public static func parseAgentEvents(line: String) -> [AgentEvent] {
        agentEvents(line: line, keyed: false)
    }

    /// The events the worker records, with each assistant message keyed by
    /// the provider's own identity (docs/specs/2026-09-23-provider-message-
    /// identity-plan.md). `parseAgentEvents` keeps the unkeyed shapes that
    /// utility-prompt collectors aggregate, until those paths move over too.
    public static func parseIdentifiedAgentEvents(line: String) -> [AgentEvent] {
        agentEvents(line: line, keyed: true)
    }

    private static func agentEvents(line: String, keyed: Bool) -> [AgentEvent] {
        let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return [] }

        guard let data = trimmed.data(using: .utf8),
              let json = try? JSONSerialization.jsonObject(with: data) else {
            // A frame whose JSON broke (Copilot's own `******` masking breaks
            // its escaping) is a diagnostic, never answer text.
            if trimmed.hasPrefix("{\"") {
                return [.unknown(provider: "copilot", type: "malformed_json", raw: trimmed)]
            }
            return parsePlainTextAgentEvents(line: trimmed)
        }
        guard let object = json as? [String: Any] else {
            return [.unknown(provider: "copilot", type: "unknown", raw: trimmed)]
        }

        return events(from: object, raw: trimmed, keyed: keyed)
    }

    private static func events(from object: [String: Any], raw: String, keyed: Bool) -> [AgentEvent] {
        let type = firstStringIncludingPayload(in: object, keys: ["type", "event", "kind", "sessionUpdate", "name"]) ?? "unknown"
        let normalized = type.lowercased()

        if ["event", "message", "data", "payload"].contains(normalized),
           let payload = payloadObject(in: object),
           firstString(in: payload, keys: ["type", "event", "kind", "sessionUpdate", "name"]) != nil {
            return events(from: payload, raw: raw, keyed: keyed)
        }

        // These Copilot frames carry provider failures inside the stream. Handle
        // them before the broad `session.*` metadata case below, so an empty
        // stderr does not hide quota, auth, or rate-limit details from the run
        // failure classifier.
        if ["model.call_failure", "session.error", "subagent.failed"].contains(normalized) {
            return [.failed(message: failureMessage(in: object, raw: raw))]
        }

        if normalized == "session.shutdown",
           let events = sessionShutdownEvents(from: object) {
            return events
        }

        if normalized.hasPrefix("session.") {
            return sessionEvent(from: object, type: type, raw: raw)
        }

        if normalized == "user.message" || normalized == "assistant.turn_start" || normalized == "assistant.turn_end" {
            return [.control(type: normalized)]
        }

        if normalized == "assistant.message_start" || normalized == "abort" {
            return [.control(type: normalized)]
        }

        // Ephemeral per-model-call bookends. A failed call arrives as
        // `model.call_failure` above, so these carry nothing the run's outcome
        // needs; left unhandled they were logged as unknown provider shapes at
        // warning level on every run. `model.call_final_result` also carries
        // the call's result code (`"result": "success"`), which the text
        // fallback below recorded as an update of the agent's after every tool
        // call and after the answer.
        if normalized == "model.call_start" || normalized == "model.call_finished" || normalized == "model.call_final_result" {
            return [.control(type: normalized)]
        }

        // Prompt-cache telemetry (CLI 1.0.98 and later): token counts and the
        // reason the provider re-read a prompt it had cached. Its schema marks
        // it ephemeral and it holds nothing the agent said or did.
        if normalized == "prompt_cache_break" {
            return [.control(type: normalized)]
        }

        // `assistant.idle` is Copilot lifecycle metadata emitted after a turn,
        // including after an aborted process. The process exit path owns the
        // actual success/failure outcome; keep this marker transient so it
        // cannot become an unknown durable event or extend actionable work.
        if normalized == "assistant.idle" {
            return [.control(type: normalized)]
        }

        // What Copilot tells the model, not what the agent says: instruction
        // updates (sandbox guidance since CLI 1.0.114) and the system prompt.
        // Their `content` fell to the text fallback below and opened the answer
        // with a `<system_reminder>` block.
        if normalized == "instruction.update" || normalized == "system.message" {
            return [.control(type: normalized)]
        }

        if normalized == "assistant.reasoning" || normalized == "assistant.reasoning_delta" {
            if let text = textValue(in: object), !text.isEmpty {
                return [.thinking(text: text)]
            }
            return [.control(type: normalized)]
        }

        // Copilot streams one tool call's JSON arguments as many deltas before
        // emitting the authoritative tool.execution_start event. Treating each
        // fragment as a tool invocation makes one call look like a retry loop.
        if normalized == "assistant.tool_call_delta" {
            return [.control(type: normalized)]
        }

        // Copilot explicitly marks these events ephemeral. Partial output and
        // progress messages are live tool activity, not independently final
        // results or new tool invocations. Preserve them as non-durable
        // control events so the process watchdog sees liveness while only the
        // authoritative tool.execution_complete enters task history.
        if normalized == "tool.execution_partial_result"
            || normalized == "tool.execution_progress" {
            // The control keeps the watchdog's liveness; the signal names the
            // operation the activity belongs to, for the live view only.
            let payload = payloadObject(in: object) ?? object
            guard let operationID = firstString(in: payload, keys: ["toolCallId", "tool_call_id", "toolUseId", "callId"]) else {
                return [.control(type: normalized)]
            }
            return [.control(type: normalized), .operation(.progress(operationID: operationID))]
        }

        // A notification the CLI injects for the model is the provider
        // speaking, not the agent. Left to the text fallback below, a
        // background shell finishing was recorded as an assistant update with
        // its `<system_notification>` wrapper intact.
        if normalized == "system.notification" {
            return systemNotificationEvents(from: object, type: normalized)
        }

        if normalized == "assistant.message_delta" {
            if let text = textValue(in: object), !text.isEmpty {
                if keyed, let key = messageKey(in: object) {
                    return [.assistantMessage(.fragment(AssistantMessageFragment(key: key, kind: .delta, text: text)))]
                }
                return [.text(text: text)]
            }
            return [.control(type: normalized)]
        }

        // A message with an id is keyed: its deltas build the draft and this
        // copy, narration with tool requests included, is its final text. The
        // recorder keeps every message once, in order, so neither the
        // commentary/final_answer labels nor last-completed-wins decide what
        // is recorded (docs/specs/2026-09-23-provider-message-identity-plan.md).
        if keyed, normalized == "assistant.message", let key = messageKey(in: object) {
            if let text = textValue(in: object), !text.isEmpty {
                return [.assistantMessage(.fragment(AssistantMessageFragment(key: key, kind: .final, text: text)))]
            }
            return [.control(type: hasToolRequests(in: object) ? "assistant.message.tool_request" : normalized)]
        }

        if normalized == "assistant.message" {
            // Copilot labels these `commentary` while it narrates and
            // `final_answer` for the answer, and it is tempting to route
            // commentary to `.text` so it can never be mistaken for the
            // answer. It must not be: `AgentEventRecorder` appends `.text` to
            // `run.output` and marks the output stream-assembled, after which
            // `recordCompletedOutput` refuses to replace it — so the preamble
            // would stick as the answer and the real final answer would be
            // dropped. Leaving both as completions keeps last-completed-wins,
            // where the final answer is simply the last one to arrive.
            //
            // A message carrying tool requests is an intermediate model
            // envelope. The matching tool.execution_start owns the actionable
            // event; this envelope is not a completed assistant response.
            if hasToolRequests(in: object) {
                if let text = textValue(in: object), !text.isEmpty {
                    return [.text(text: text)]
                }
                return [.control(type: "assistant.message.tool_request")]
            }
            if let text = textValue(in: object), !text.isEmpty {
                return [.completed(summary: text)]
            }
            return [.completed(summary: nil)]
        }

        if normalized == "agent_message_chunk",
           let text = textValue(in: object) {
            return [.text(text: text)]
        }

        if normalized == "agent_thought_chunk" || normalized == "thinking" || normalized.contains("reasoning") {
            if let text = textValue(in: object) {
                return [.thinking(text: text)]
            }
        }

        if normalized.contains("permission") || normalized.contains("approval") {
            let tool = toolName(in: object)
            let reason = textValue(in: object) ?? raw
            return [.permissionRequested(tool: tool, reason: reason)]
        }

        if normalized.contains("error") || normalized == "failed" {
            return [.failed(message: textValue(in: object) ?? raw)]
        }

        if isToolUse(normalized, object: object) {
            let name = toolName(in: object)
            let id = toolID(in: object)
            let use = AgentEvent.toolUse(name: name, id: id, inputSummary: inputSummary(in: object, toolName: name))
            // apply_patch names its files in the patch itself.
            guard name == "apply_patch",
                  let patch = argumentText(in: object) else { return [use] }
            return [use] + patchedFileChanges(in: patch)
        }

        if isToolResult(normalized, object: object) {
            let id = toolID(in: object)
            let explicitError = boolValueIncludingPayload(
                in: object,
                keys: ["is_error", "isError", "error"]
            )
            let success = boolValueIncludingPayload(in: object, keys: ["success", "succeeded", "ok"])
            return [.toolResult(
                id: id,
                content: textValue(in: object) ?? raw,
                isError: explicitError ?? success.map { !$0 } ?? false
            )]
        }

        if normalized == "assistant.usage" {
            let cost = doubleValueIncludingPayload(in: object, keys: ["costUSD", "cost_usd", "total_cost_usd"])
            let duration = intValueIncludingPayload(in: object, keys: ["duration_ms", "durationMs"])
            let turns = intValueIncludingPayload(in: object, keys: ["turns", "num_turns", "numTurns"])
            guard let totals = object[CopilotStreamAccounting.totalsKey] as? [String: Any],
                  let input = totals["input"] as? Int, let output = totals["output"] as? Int else {
                return cost != nil || duration != nil || turns != nil
                    ? [.usageMetadata(costUSD: cost, durationMs: duration, turns: turns)]
                    : [.control(type: "assistant.usage")]
            }
            return [.stats(inputTokens: input, outputTokens: output, costUSD: cost, durationMs: duration, turns: turns)]
        }

        if normalized.contains("usage") || normalized.contains("stats") || normalized == "result" {
            // Copilot names its session only here, at the end of the run.
            let session: [AgentEvent] = normalized == "result"
                ? firstStringIncludingPayload(in: object, keys: ["sessionId", "session_id"])
                    .map { [.started(sessionID: $0, model: nil)] } ?? []
                : []
            let input = tokenCountIncludingPayload(in: object, keys: ["input_tokens", "inputTokens", "prompt_tokens", "promptTokens"])
                ?? nestedTokenCountIncludingPayload(object, path: ["usage", "input_tokens"])
                ?? nestedTokenCountIncludingPayload(object, path: ["usage", "inputTokens"])
                ?? nestedTokenCountIncludingPayload(object, path: ["usage", "prompt_tokens"])
            let output = tokenCountIncludingPayload(in: object, keys: ["output_tokens", "outputTokens", "completion_tokens", "completionTokens"])
                ?? nestedTokenCountIncludingPayload(object, path: ["usage", "output_tokens"])
                ?? nestedTokenCountIncludingPayload(object, path: ["usage", "outputTokens"])
                ?? nestedTokenCountIncludingPayload(object, path: ["usage", "completion_tokens"])
            let cost = doubleValueIncludingPayload(in: object, keys: ["costUSD", "cost_usd", "total_cost_usd"])
                ?? nestedDoubleIncludingPayload(object, path: ["usage", "costUSD"])
                ?? nestedDoubleIncludingPayload(object, path: ["usage", "cost_usd"])
            let duration = intValueIncludingPayload(in: object, keys: ["duration_ms", "durationMs"])
            let turns = intValueIncludingPayload(in: object, keys: ["turns", "num_turns", "numTurns"])

            var events: [AgentEvent] = []
            if input != nil || output != nil {
                events.append(.stats(inputTokens: input ?? 0, outputTokens: output ?? 0, costUSD: cost, durationMs: duration, turns: turns))
            } else if cost != nil || duration != nil || turns != nil {
                events.append(.usageMetadata(costUSD: cost, durationMs: duration, turns: turns))
            }
            if normalized == "result" {
                if let message = nestedStringIncludingPayload(object, path: ["error", "message"])
                    ?? firstStringIncludingPayload(in: object, keys: ["error"]) {
                    return session + events + [.failed(message: message)]
                }
                if let exitCode = ProviderUsageArithmetic.reportedCount(object["exitCode"]), exitCode != 0 {
                    let message = textValue(in: object) ?? "GitHub Copilot CLI reported exit code \(exitCode)."
                    return session + events + [.failed(message: message)]
                }
            }
            if let text = textValue(in: object), !text.isEmpty {
                events.append(.completed(summary: text))
            } else if normalized == "result" || normalized.contains("completed") {
                events.append(.completed(summary: nil))
            }
            // Tag the frame so `parseAll` can tell this completion — the one
            // that ends the run — from the `assistant.message` kind, which
            // carries the same case but can land mid-run. A pure usage frame
            // (no completion at all) stays non-terminal.
            if normalized == "result" {
                events.append(.control(type: resultFrameControlType))
            }
            return events.isEmpty ? [.unknown(provider: "copilot", type: type, raw: raw)] : session + events
        }

        // A frame this parser has no case for is the agent's text only when
        // it can be the agent speaking. Every frame of another namespace that
        // reached this point with a text-like field was Copilot's own
        // bookkeeping, stored as an update of the agent's: the result code of
        // `model.call_final_result`, the model-facing text of
        // `instruction.update` and `system.notification`. Each has its case
        // above now; this keeps the next one a diagnostic.
        if speaksForTheAgent(normalized), let text = textValue(in: object), !text.isEmpty {
            return [.text(text: text)]
        }

        return [.unknown(provider: "copilot", type: type, raw: raw)]
    }

    /// Whether a frame type without a case of its own may carry the agent's
    /// words. Copilot names who a frame speaks for before the dot: the agent
    /// is `assistant.`, or `agent.` in older shapes. A type without a
    /// namespace is an older or ACP shape and is read as before.
    private static func speaksForTheAgent(_ normalizedType: String) -> Bool {
        !normalizedType.contains(".")
            || normalizedType.hasPrefix("assistant.")
            || normalizedType.hasPrefix("agent.")
    }

    /// `kind.type` values that report a background job ending. The job's own
    /// id and exit code ride on `kind`; `content` is the model-facing text.
    private static func systemNotificationEvents(from object: [String: Any], type: String) -> [AgentEvent] {
        let payload = payloadObject(in: object) ?? object
        let kind = payload["kind"] as? [String: Any] ?? [:]
        let kindType = firstString(in: kind, keys: ["type"])?.lowercased() ?? ""
        let summary = textValue(in: object).map(strippingNotificationTags).flatMap { $0.isEmpty ? nil : $0 }
        if kindType.hasSuffix("_completed") || kindType.hasSuffix("_failed") {
            let exitCode = intValue(in: kind, keys: ["exitCode", "exit_code"])
            let status = firstString(in: kind, keys: ["status"]) ?? (kindType.hasSuffix("_failed") ? "failed" : nil)
            return [.operation(.backgroundJobFinished(AgentBackgroundJobEvent(
                jobID: firstString(in: kind, keys: ["shellId", "shell_id", "jobId", "job_id", "agentId", "agent_id", "id"]) ?? "",
                kind: kindType,
                outcome: AgentOperationOutcome(providerStatus: status, exitCode: exitCode),
                exitCode: exitCode,
                summary: summary
            )))]
        }
        // The control is what the process monitor sees: the provider is alive.
        guard let summary else { return [.control(type: type)] }
        return [.control(type: type), .notice(message: summary)]
    }

    /// The text of a notification without the `<system_notification>` wrapper
    /// the CLI adds for the model.
    static func strippingNotificationTags(_ text: String) -> String {
        text.replacingOccurrences(
            of: #"</?system[_-]notification[^>]*>"#,
            with: "",
            options: [.regularExpression, .caseInsensitive]
        ).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func parsedEvent(from event: AgentEvent) -> ParsedEvent? {
        switch event {
        case .control(let type):
            return .control(type: type)
        case .started(let sessionID, let model):
            return .systemInit(model: model, sessionId: sessionID)
        case .thinking(let text):
            return .thinking(text: text)
        case .text(let text):
            return .text(text: text)
        case .assistantMessage(let message):
            return message.text.map { .text(text: $0) }
        case .toolUse(let name, let id, let inputSummary):
            let input: [String: Any]? = inputSummary.map { ["summary": $0] }
            return .toolUse(name: name, id: id, input: input)
        case .toolResult(let id, let content, let isError):
            return .toolResult(toolId: id, content: content, isError: isError)
        case .permissionRequested(let tool, let reason):
            return .permissionDenied(tool: tool, reason: reason)
        case .usageMetadata:
            return .control(type: "usage.metadata")
        case .stats(let input, let output, _, _, _):
            return .usage(totalInputTokens: input, totalOutputTokens: output)
        case .astraProtocol(let event):
            return .astraProtocol(event)
        case .completed(let summary):
            // `parseAll` decides whether a completion ends the run, because
            // only it can see whether the frame was the result envelope. On
            // its own a completion is an assistant message: visible progress.
            guard let summary, !summary.isEmpty else { return nil }
            return .text(text: summary)
        case .failed(let message):
            return .result(text: message, costUSD: nil, totalInputTokens: 0, totalOutputTokens: 0, durationMs: nil, numTurns: nil, isError: true)
        case .notice:
            return nil
        case .operation(let signal):
            return signal.monitorControlType.map { .control(type: $0) }
        case .fileChange(let path, let kind, let summary, let oldString, let newString, _):
            let toolName = kind.lowercased().contains("write") ? "Write" : "Edit"
            var input: [String: Any] = ["file_path": path]
            if let summary, !summary.isEmpty {
                input["summary"] = summary
            }
            if let oldString {
                input["old_string"] = oldString
            }
            if let newString {
                input["new_string"] = newString
            }
            return .toolUse(name: toolName, id: "", input: input)
        case .teamEvent:
            return nil
        case .unknown:
            return nil
        }
    }

    private static func isToolUse(_ type: String, object: [String: Any]) -> Bool {
        if type.contains("tool") && (type.contains("use") || type.contains("call") || type.contains("start")) {
            return true
        }
        if hasAnyKey(in: object, keys: ["tool", "toolName", "tool_call_id", "toolUseId", "callId"]) {
            return !isToolResult(type, object: object)
        }
        return false
    }

    private static func isToolResult(_ type: String, object: [String: Any]) -> Bool {
        type.contains("tool") && (type.contains("result") || type.contains("output") || type.contains("complete"))
            || hasAnyKey(in: object, keys: ["toolResult"])
    }

    private static func inputSummary(in object: [String: Any], toolName: String?) -> String? {
        if shouldPreferActionSummary(for: toolName) {
            if let command = firstStringIncludingPayload(in: object, keys: ["command", "cmd"]) {
                return command
            }
            if let command = argumentStringIncludingPayload(in: object, keys: ["command", "cmd"]) {
                return command
            }
            if let path = argumentStringIncludingPayload(in: object, keys: ["file_path", "path", "target_path"]) {
                return path
            }
            if let url = argumentStringIncludingPayload(in: object, keys: ["url", "uri"]) {
                return url
            }
        }
        if let input = object["input"] ?? object["arguments"] ?? object["args"] {
            return stableInputSummary(input)
        }
        if let payload = payloadObject(in: object),
           let input = payload["input"] ?? payload["arguments"] ?? payload["args"] {
            return stableInputSummary(input)
        }
        return nil
    }

    private static func shouldPreferActionSummary(for toolName: String?) -> Bool {
        let normalized = toolName?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() ?? ""
        return [
            "bash", "shell",
            "read", "view", "grep", "glob",
            "write", "create", "edit", "multiedit", "multi_edit", "apply_patch",
            "webfetch", "websearch"
        ].contains(normalized)
    }

    private static func textValue(in object: [String: Any]) -> String? {
        if let text = firstStringIncludingPayload(in: object, keys: ["text", "message", "content", "delta", "deltaContent", "delta_content", "chunk", "output", "result", "summary"]) {
            return text
        }
        if let text = nestedStringIncludingPayload(object, path: ["result", "content"])
            ?? nestedStringIncludingPayload(object, path: ["result", "detailedContent"])
            ?? nestedStringIncludingPayload(object, path: ["error", "message"]) {
            return text
        }
        if let text = nestedString(object, path: ["content", "text"]) {
            return text
        }
        if let text = nestedString(object, path: ["message", "content"]) {
            return text
        }
        if let text = nestedString(object, path: ["delta", "text"]) {
            return text
        }
        if let text = nestedString(object, path: ["delta", "content"]) {
            return text
        }
        if let text = nestedStringIncludingPayload(object, path: ["content", "text"])
            ?? nestedStringIncludingPayload(object, path: ["message", "content"])
            ?? nestedStringIncludingPayload(object, path: ["message", "text"])
            ?? nestedStringIncludingPayload(object, path: ["delta", "text"])
            ?? nestedStringIncludingPayload(object, path: ["delta", "content"]) {
            return text
        }
        if let text = nestedContentText(object["content"]) {
            return text
        }
        if let message = object["message"] as? [String: Any],
           let text = nestedContentText(message["content"]) {
            return text
        }
        if let payload = payloadObject(in: object),
           let text = nestedContentText(payload) {
            return text
        }
        if let delta = object["delta"] as? [String: Any],
           let text = nestedContentText(delta["content"]) ?? nestedContentText(delta["message"]) {
            return text
        }
        return nil
    }

    private static func failureMessage(in object: [String: Any], raw: String) -> String {
        let message = firstStringIncludingPayload(
            in: object,
            keys: ["message", "error", "reason", "detail"]
        )
            ?? nestedStringIncludingPayload(object, path: ["error", "message"])
            ?? raw
        guard let statusCode = intValueIncludingPayload(in: object, keys: ["statusCode", "status_code", "httpStatus"]) else {
            return message
        }
        return "HTTP \(statusCode): \(message)"
    }

    private static func sessionEvent(from object: [String: Any], type: String, raw: String) -> [AgentEvent] {
        let sessionID = firstStringIncludingPayload(in: object, keys: ["session_id", "sessionId"])
            ?? payloadObject(in: object).flatMap { firstString(in: $0, keys: ["id"]) }
            ?? nestedStringIncludingPayload(object, path: ["session", "id"])
            ?? nestedStringIncludingPayload(object, path: ["session", "sessionId"])
        let model = firstStringIncludingPayload(in: object, keys: ["model"])
            ?? nestedStringIncludingPayload(object, path: ["session", "model"])
        if sessionID != nil || model != nil {
            return [.started(sessionID: sessionID, model: model)]
        }
        return [.control(type: type.lowercased())]
    }

    private static func sessionShutdownEvents(from object: [String: Any]) -> [AgentEvent]? {
        guard let payload = payloadObject(in: object),
              let modelMetrics = payload["modelMetrics"] as? [String: Any] else {
            return nil
        }

        var input = 0
        var output = 0
        var turns = 0
        var cost: Double?
        var hasTokenCounts = false
        for value in modelMetrics.values {
            guard let entry = value as? [String: Any] else { continue }
            let usage = entry["usage"] as? [String: Any]
            let uncachedInput = tokenCount(
                in: usage,
                fallback: entry,
                keys: ["inputTokens", "input_tokens", "promptTokens", "prompt_tokens"]
            )
            let cacheReadInput = tokenCount(
                in: usage,
                fallback: entry,
                keys: ["cacheReadTokens", "cacheReadInputTokens", "cache_read_input_tokens"]
            )
            let cacheWriteInput = tokenCount(
                in: usage,
                fallback: entry,
                keys: ["cacheWriteTokens", "cacheCreationInputTokens", "cache_creation_input_tokens"]
            )
            let reportedOutput = tokenCount(
                in: usage,
                fallback: entry,
                keys: ["outputTokens", "output_tokens", "completionTokens", "completion_tokens"]
            )
            hasTokenCounts = hasTokenCounts || [uncachedInput, cacheReadInput, cacheWriteInput, reportedOutput].contains { $0 != nil }
            input = ProviderUsageArithmetic.sum([input, uncachedInput ?? 0, cacheReadInput ?? 0, cacheWriteInput ?? 0])
            output = ProviderUsageArithmetic.adding(output, reportedOutput ?? 0)
            if let modelCost = usage.flatMap({ doubleValue(in: $0, keys: ["costUSD", "cost_usd", "total_cost_usd"]) })
                ?? doubleValue(in: entry, keys: ["costUSD", "cost_usd", "total_cost_usd"]), modelCost.isFinite, modelCost >= 0 {
                cost = min(Double.greatestFiniteMagnitude, (cost ?? 0) + modelCost)
            }
            if let requests = entry["requests"] as? [String: Any] {
                turns = ProviderUsageArithmetic.adding(turns, intValue(in: requests, keys: ["count"]) ?? 0)
            }
        }

        let duration = intValue(in: payload, keys: ["totalApiDurationMs", "durationMs", "duration_ms"])
        guard hasTokenCounts else {
            return cost != nil || duration != nil || turns > 0
                ? [.usageMetadata(costUSD: cost, durationMs: duration, turns: turns > 0 ? turns : nil)] : nil
        }
        return [.stats(
            inputTokens: input,
            outputTokens: output,
            costUSD: cost,
            durationMs: duration,
            turns: turns > 0 ? turns : nil
        )]
    }

    private static func tokenCount(in primary: [String: Any]?, fallback: [String: Any], keys: [String]) -> Int? {
        primary.flatMap { tokenCount(in: $0, keys: keys) } ?? tokenCount(in: fallback, keys: keys)
    }

    private static func tokenCount(in object: [String: Any], keys: [String]) -> Int? {
        keys.lazy.compactMap { tokenCount(object[$0]) }.first
    }

    private static func tokenCount(_ value: Any?) -> Int? {
        if let string = value as? String, let count = Int(string), count >= 0 { return count }
        return ProviderUsageArithmetic.reportedCount(value)
    }

    private static func nestedContentText(_ value: Any?) -> String? {
        if let text = value as? String, !text.isEmpty {
            return text
        }
        if let dictionary = value as? [String: Any] {
            if let text = firstString(in: dictionary, keys: ["text", "content", "delta", "deltaContent", "delta_content", "message", "summary", "chunk", "output", "result"]) {
                return text
            }
            if let text = nestedContentText(dictionary["data"]) {
                return text
            }
            if let text = nestedContentText(dictionary["content"]) {
                return text
            }
            if let text = nestedContentText(dictionary["delta"]) {
                return text
            }
            if let text = nestedContentText(dictionary["message"]) {
                return text
            }
            return nil
        }
        if let array = value as? [Any] {
            let parts = array.compactMap { item -> String? in
                guard let dictionary = item as? [String: Any] else {
                    return item as? String
                }
                let blockType = firstString(in: dictionary, keys: ["type"])?.lowercased()
                if blockType == nil || blockType == "text" || blockType == "text_delta" || blockType == "output_text" {
                    return nestedContentText(dictionary)
                }
                return nil
            }
            let text = parts.joined()
            return text.isEmpty ? nil : text
        }
        return nil
    }

    private static func toolName(in object: [String: Any]) -> String {
        firstStringIncludingPayload(in: object, keys: ["tool", "toolName", "name"])
            ?? nestedString(object, path: ["tool", "name"])
            ?? nestedString(object, path: ["data", "tool", "name"])
            ?? nestedStringIncludingPayload(object, path: ["tool", "name"])
            ?? textValue(in: object).flatMap(inferredToolName)
            ?? firstStringIncludingPayload(in: object, keys: ["toolUseId", "tool_call_id", "callId", "id"])
            ?? firstStringIncludingPayload(in: object, keys: ["command", "cmd"])
            ?? "unknown"
    }

    private static func inferredToolName(from text: String) -> String? {
        let patterns = [
            #"(?i)permission denied:\s*tool\s+([A-Za-z0-9_()./\-]+)"#,
            #"(?i)tool\s+([A-Za-z0-9_()./\-]+)\s+is\s+not\s+allowed"#,
            #"(?i)user denied\s+(?:the\s+)?([A-Za-z0-9_()./\-]+)\s+tool"#,
            #"(?i)approval (?:needed|required).*?\bfor\s+([A-Za-z0-9_()./\-]+)"#
        ]
        for pattern in patterns {
            guard let regex = try? NSRegularExpression(pattern: pattern) else { continue }
            let range = NSRange(text.startIndex..<text.endIndex, in: text)
            guard let match = regex.firstMatch(in: text, range: range),
                  match.numberOfRanges > 1,
                  let valueRange = Range(match.range(at: 1), in: text) else {
                continue
            }
            let value = String(text[valueRange]).trimmingCharacters(in: .whitespacesAndNewlines)
            if !value.isEmpty {
                return value
            }
        }
        return nil
    }

    private static func plainTextPermissionPrompt(line: String) -> (tool: String, reason: String, isBlocking: Bool)? {
        let lower = line.lowercased()
        if lower.contains("permission denied and could not request permission from user") {
            return (
                tool: inferredToolName(from: line) ?? "ToolApproval",
                reason: line,
                isBlocking: true
            )
        }
        if lower.contains("allow access to these paths") && lower.contains("(y/n)") {
            return (
                tool: "WorkspaceAccess",
                reason: line,
                isBlocking: true
            )
        }
        if lower.contains("outside the allowed directories") {
            return (
                tool: "WorkspaceAccess",
                reason: line,
                isBlocking: false
            )
        }
        if lower.contains("permission denied") {
            return (
                tool: inferredToolName(from: line) ?? "ToolApproval",
                reason: line,
                isBlocking: false
            )
        }
        return nil
    }

    private static func toolID(in object: [String: Any]) -> String {
        firstString(in: object, keys: ["toolUseId", "tool_call_id", "toolCallId", "callId"])
            ?? payloadObject(in: object).flatMap { firstString(in: $0, keys: ["toolUseId", "tool_call_id", "toolCallId", "callId", "id"]) }
            ?? firstString(in: object, keys: ["id"])
            ?? ""
    }

    private static func firstStringIncludingPayload(in object: [String: Any], keys: [String]) -> String? {
        firstString(in: object, keys: keys)
            ?? payloadObject(in: object).flatMap { firstString(in: $0, keys: keys) }
    }

    private static func intValueIncludingPayload(in object: [String: Any], keys: [String]) -> Int? {
        intValue(in: object, keys: keys)
            ?? payloadObject(in: object).flatMap { intValue(in: $0, keys: keys) }
    }

    private static func tokenCountIncludingPayload(in object: [String: Any], keys: [String]) -> Int? {
        tokenCount(in: object, keys: keys)
            ?? payloadObject(in: object).flatMap { tokenCount(in: $0, keys: keys) }
    }

    private static func doubleValueIncludingPayload(in object: [String: Any], keys: [String]) -> Double? {
        doubleValue(in: object, keys: keys)
            ?? payloadObject(in: object).flatMap { doubleValue(in: $0, keys: keys) }
    }

    private static func boolValueIncludingPayload(in object: [String: Any], keys: [String]) -> Bool? {
        boolValue(in: object, keys: keys)
            ?? payloadObject(in: object).flatMap { boolValue(in: $0, keys: keys) }
    }

    private static func boolValue(in object: [String: Any], keys: [String]) -> Bool? {
        for key in keys {
            if let value = object[key] as? Bool { return value }
            if let value = object[key] as? NSNumber { return value.boolValue }
        }
        return nil
    }

    private static func argumentStringIncludingPayload(in object: [String: Any], keys: [String]) -> String? {
        argumentString(in: object, keys: keys)
            ?? payloadObject(in: object).flatMap { argumentString(in: $0, keys: keys) }
    }

    private static func argumentString(in object: [String: Any], keys: [String]) -> String? {
        for containerKey in ["input", "arguments", "args"] {
            if let dictionary = object[containerKey] as? [String: Any],
               let value = firstString(in: dictionary, keys: keys) {
                return value
            }
            if let text = object[containerKey] as? String,
               let dictionary = jsonDictionary(from: text),
               let value = firstString(in: dictionary, keys: keys) {
                return value
            }
        }
        return nil
    }

    private static func nestedTokenCountIncludingPayload(_ object: [String: Any], path: [String]) -> Int? {
        tokenCount(nestedValue(object, path: path))
            ?? payloadObject(in: object).flatMap { tokenCount(nestedValue($0, path: path)) }
    }

    private static func nestedDoubleIncludingPayload(_ object: [String: Any], path: [String]) -> Double? {
        nestedDouble(object, path: path)
            ?? payloadObject(in: object).flatMap { nestedDouble($0, path: path) }
    }

    private static func hasAnyKey(in object: [String: Any], keys: [String]) -> Bool {
        if keys.contains(where: { object[$0] != nil }) {
            return true
        }
        guard let payload = payloadObject(in: object) else {
            return false
        }
        return keys.contains { payload[$0] != nil }
    }

    /// The raw `arguments` / `input` of a tool frame when it is a string, as
    /// apply_patch sends its patch.
    private static func argumentText(in object: [String: Any]) -> String? {
        for container in [object, payloadObject(in: object)].compactMap({ $0 }) {
            for key in ["arguments", "input", "args"] {
                if let text = container[key] as? String { return text }
            }
        }
        return nil
    }

    /// One file change per `*** Add File:` / `*** Update File:` / `*** Delete
    /// File:` header of an apply_patch patch.
    private static func patchedFileChanges(in patch: String) -> [AgentEvent] {
        let headers = [("*** Add File: ", "add"), ("*** Update File: ", "update"), ("*** Delete File: ", "delete")]
        return patch.components(separatedBy: "\n").compactMap { line in
            for (header, kind) in headers where line.hasPrefix(header) {
                let path = String(line.dropFirst(header.count)).trimmingCharacters(in: .whitespaces)
                return path.isEmpty ? nil : .fileChange(path: path, kind: kind, summary: nil)
            }
            return nil
        }
    }

    /// `copilot:<messageId>`, shared by a message's deltas and its final copy.
    private static func messageKey(in object: [String: Any]) -> String? {
        guard let id = firstStringIncludingPayload(in: object, keys: ["messageId", "message_id"]), !id.isEmpty else {
            return nil
        }
        return "copilot:\(id)"
    }

    private static func hasToolRequests(in object: [String: Any]) -> Bool {
        for candidate in [object, payloadObject(in: object)].compactMap({ $0 }) {
            for key in ["toolRequests", "tool_requests"] {
                if let requests = candidate[key] as? [Any], !requests.isEmpty {
                    return true
                }
            }
        }
        return false
    }

    private static func payloadObject(in object: [String: Any]) -> [String: Any]? {
        if let data = object["data"] as? [String: Any] {
            return data
        }
        if let payload = object["payload"] as? [String: Any] {
            return payload
        }
        return nil
    }

    private static func firstString(in object: [String: Any], keys: [String]) -> String? {
        for key in keys {
            if let value = object[key] as? String, !value.isEmpty {
                return value
            }
        }
        return nil
    }

    private static func intValue(in object: [String: Any], keys: [String]) -> Int? {
        for key in keys {
            if let value = object[key] as? Int { return value }
            if let value = object[key] as? Double, let integer = Int(exactly: value) { return integer }
            if let value = object[key] as? String, let int = Int(value) { return int }
        }
        return nil
    }

    private static func doubleValue(in object: [String: Any], keys: [String]) -> Double? {
        for key in keys {
            if let value = object[key] as? Double { return value }
            if let value = object[key] as? Int { return Double(value) }
            if let value = object[key] as? String, let double = Double(value) { return double }
        }
        return nil
    }

    private static func nestedString(_ object: [String: Any], path: [String]) -> String? {
        nestedValue(object, path: path) as? String
    }

    private static func nestedStringIncludingPayload(_ object: [String: Any], path: [String]) -> String? {
        nestedString(object, path: path)
            ?? payloadObject(in: object).flatMap { nestedString($0, path: path) }
    }

    private static func nestedDouble(_ object: [String: Any], path: [String]) -> Double? {
        let value = nestedValue(object, path: path)
        if let double = value as? Double { return double }
        if let int = value as? Int { return Double(int) }
        if let string = value as? String { return Double(string) }
        return nil
    }

    private static func nestedValue(_ object: [String: Any], path: [String]) -> Any? {
        var current: Any = object
        for key in path {
            guard let dictionary = current as? [String: Any],
                  let next = dictionary[key] else {
                return nil
            }
            current = next
        }
        return current
    }

    private static func stableJSONString(_ value: Any) -> String? {
        guard JSONSerialization.isValidJSONObject(value),
              let data = try? JSONSerialization.data(withJSONObject: value, options: [.sortedKeys]),
              let string = String(data: data, encoding: .utf8) else {
            return nil
        }
        return string
    }

    private static func stableInputSummary(_ value: Any) -> String? {
        if let string = value as? String {
            let trimmed = string.trimmingCharacters(in: .whitespacesAndNewlines)
            return trimmed.isEmpty ? nil : trimmed
        }
        return stableJSONString(value)
    }

    private static func jsonDictionary(from text: String) -> [String: Any]? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.hasPrefix("{"),
              let data = trimmed.data(using: .utf8),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return nil
        }
        return object
    }
}
