# CodeShape terminal output

The terminal renders all displayed prose in CodeShape by default. Request a complete model response with streaming disabled. Once the decision is durable, display a final answer in one update. This lets the formatter see the end of each sentence and keeps earlier lines from moving as more words arrive.

## What gets formatted

Apply the same renderer to prose in submitted messages, assistant answers, recalled passages, and replayed conversations. While the user is typing, the input editor shows exactly what they type. In a mixed reply, shape the explanatory paragraphs and preserve fenced code blocks, inline code, and preformatted text. Display commands, stdout, stderr, and structured tool payloads literally, even when they contain English sentences.

Format at display time. The event log stores the original text, and model requests use that text. Replay and terminal resize can lay out the same event at a different width. Interpret codemode and injection requests from the complete model reply before any display formatting.

## Markdown structure and copying

**Explicit document structure takes precedence over CodeShape.** Parse Markdown blocks and inline spans before choosing visual line breaks. Honor explicit Markdown hard breaks wherever they occur.

| Content | Rendering rule |
| --- | --- |
| Paragraph | Shape the prose and preserve emphasis, links, and inline code. Quoted words within a sentence wrap with the surrounding prose. |
| Block quote | Preserve quote depth, paragraphs, and explicit breaks. Use ordinary wrapping inside the quote and repeat the quote gutter at the same depth on continuation rows. Keep nested lists, code blocks, and quotes in their original structure. |
| Heading or list | Retain heading levels, list markers, numbering, and nesting. Shape prose within list items and align continuation rows under the item text. |
| Table, code block, diff, or command output | Preserve spacing and line boundaries. Allow horizontal scrolling when wrapping would break alignment. |
| Literal Markdown source | Display as code, with quote markers, emphasis delimiters, backticks, and whitespace visible. |

The app’s copy action returns the original text of the selected passage, including its Markdown delimiters and authored line breaks. Visual wraps, clause indentation, and repeated quote gutters exist only on screen.

## How prose becomes rows

1. Apply the following steps to prose eligible for shaping under the Markdown rules above. Use a target width of 56 terminal columns, reduced to the available space on a narrower screen.
2. Split prose into sentences, keeping common abbreviations and initials together. Give each sentence its own line. A sentence that fits stays on one line.
3. For longer sentences, prefer breaks at punctuation and clause boundaries. Words such as *because*, *unless*, and *when* can introduce an indented clause. Give short phrases enough room to stay together. Use two spaces per level and cap subordinate nesting at two levels.
4. Wrap any remaining long lines at word boundaries, accounting for indentation and visible terminal cell width. Keep the original words and punctuation. Color can highlight connectors, negations, and numbers. The line breaks and indentation must work in plain text.

For example, at the default width, “The agent records the command before it starts the shell because replay needs the original decision.” reads as follows.

```text
The agent records the command
  before it starts the shell
    because replay needs the original decision.
```

The reference formatter uses English word lists. For prose where those rules find no suitable clause boundary, ordinary width-aware wrapping preserves readability. [CodeShape formatter](https://codeshape.vercel.app/app.js)

## Behavioral checks

- Delay completion of a model reply. The terminal remains responsive and shows the answer only after the complete decision is durable. An interrupted response leaves no partial answer on screen.
- Display an answer containing a long explanation and a fenced Bash example. The explanation gains clause breaks, and the command retains its original characters and indentation.
- Replay the answer in a narrower terminal. The prose fits the new width, the command stays literal, and the stored answer still matches the original reply.
- Narrow a nested block quote containing a long sentence and a fenced example. Wrapped prose retains its quote depth, the example retains its indentation, and widening the terminal preserves the author’s explicit breaks.
- Copy that quotation before and after resizing. Both copies match the original Markdown, including its quote markers and fences.
