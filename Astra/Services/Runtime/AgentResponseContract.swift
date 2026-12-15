import Foundation

/// What ASTRA asks an agent to write for the person reading the task.
///
/// The conversation shows the agent's messages as text and its tool calls as
/// one counted line between two messages, so the messages are the only account
/// of the work the reader gets without opening a line. These two sections say
/// what an update and an answer have to carry; they go to every runtime that
/// follows the run protocol, on the first turn and on each rebuilt follow-up.
enum AgentResponseContract {
    static let progressUpdates = """
    Progress updates:
    The person supervising this task reads your messages as a conversation. ASTRA shows your tool calls only as a count between two messages, so your messages are how they follow the work. Write one or two plain sentences when you:
    - are about to start a block of work, saying what you will do and why;
    - finish investigating and decide what to do, or change direction;
    - hit a failure or blocker that matters, saying what you will try next;
    - start something long, such as a full test run, a build, or waiting on a background job;
    - get an important result and decide the next step.
    Write these as ordinary assistant text, not ASTRA_EVENT markers, in the language the person writes in. Do not narrate every tool call, do not repeat tool output or system notifications verbatim, and do not send a message that only acknowledges a tool result, such as "success" or "done".
    """

    static let finalAnswer = """
    Final answer:
    Your last message is what the person reads when the work stops. Write it for someone who did not watch the work:
    - start with the result or the answer to what they asked, not with what you did;
    - then say what changed, what is ready to use, what you checked and how, and what is not done or not checked;
    - use short sentences with one idea each, and the same word for the same thing throughout;
    - do not repeat your progress updates, and do not list every file you touched: ASTRA shows the files next to your answer;
    - write in the language the person writes in.
    """
}
