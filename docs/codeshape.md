# CodeShape terminal output

Credit for the CodeShape design that inspired the simplex terminal renderer goes to [@oynickj](https://x.com/oynickj). See the [original CodeShape formatter](https://codeshape.vercel.app/).

The terminal renders all displayed prose in CodeShape by default. Wait for the complete model response. Once the answer is durable, display it in one update. This lets the formatter see the end of each sentence and keeps earlier lines from moving as more words arrive.

## What gets formatted

Apply the same renderer to prose in submitted messages, assistant answers, recalled passages, and replayed conversations. While the user is typing, the input editor shows exactly what they type. In a mixed reply, shape the explanatory paragraphs and preserve fenced code blocks, inline code, and preformatted text. Display commands, stdout, stderr, and structured tool payloads literally, even when they contain English sentences.

Format at display time. The event log stores the original text, and model requests use that text. Replay and terminal resize can lay out the same event at a different width. Dispatch `codemode` only from a complete structured tool call, never from displayed text. Markdown and tags in assistant text are not execution requests.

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

## Research basis

The strongest evidence for CodeShape’s approach concerns readers interpreting a sentence or verifying a statement in technical prose. The studies below evaluated related layouts. This review found no controlled evaluation of CodeShape itself in a developer terminal.

- **Clause breaks.** Across five experiments, adults verified statements against technical passages more quickly when the text was broken at meaningful boundaries. Once those boundaries were marked, extra indentation gave no further speed advantage. A separate study found that putting every phrase on its own line slowed readers during both comprehension and proofreading tasks, on screen and on paper. Keenan suggested that uneven line lengths could explain the slowdown. Together, these findings support trying selective breaks and keeping short sentences intact. [Frase and Schwartz, 1979](https://eric.ed.gov/?id=EJ203980) · [Keenan, 1984](https://journals.uc.edu/index.php/vl/article/view/5377)
- **Grammatical indentation.** A randomized study of 90 adults found that a grammar-aware cascading layout improved sentence comprehension across three first-language groups. The researchers detected no benefit on a broader TOEFL assessment. Cascade Reading funded the study and compensated two authors. CodeShape infers relationships from connector words, so the accuracy of its indentation and the choice of two levels remain design questions. [Dempsey, Christianson, and Van Dyke, published online 2024](https://link.springer.com/article/10.1007/s11145-024-10548-1)
- **Line width.** In one screen-reading study, readers rated 55-character lines easiest, although they read 100-character lines faster than 25-character lines with similar comprehension. A second study found the highest comprehension at 55 characters among the widths tested. These findings give simplex a rationale for starting near 55 columns. The exact 56-column cap is a design choice. [Dyson and Kipping, 1998](https://journals.uc.edu/index.php/vl/article/view/5671) · [Dyson and Haselgrove, 2001](https://doi.org/10.1006/ijhc.2001.0458)
- **Highlighting.** In a study of 62 Spanish readers, bolding words selected for their importance to the passage improved comprehension in the group with dyslexia. Neither group showed a significant reading-time improvement. In a separate randomized study of 180 undergraduates, highlighting irrelevant material impaired comprehension and readers’ ability to judge how well they understood the passage. Automatically coloring connectors, negations, or numbers in terminal prose needs its own evaluation. [Rello, Saggion, and Baeza-Yates, 2014](https://aclanthology.org/W14-1204/) · [Silvers Gier, Kreiner, and Natz-Gonzalez, 2009](https://doi.org/10.3200/GENP.136.3.287-302)

### How to evaluate simplex

Compare three layouts at the same 56-column width using real agent replies. Use ordinary wrapping for the baseline, then test clause-aware breaks alone and the same breaks with indentation. Keep wording and color fixed. Rotate passages and layouts across readers so each passage appears in every layout and each reader sees it only once.

Ask questions with checkable answers, such as “Which command failed?” or “Under what condition is a retry safe?” Measure answer accuracy first, time to a correct answer second, and layout preference separately. Test color in a separate comparison with line breaks held fixed.

## Behavioral checks

- Delay completion of a model reply. The terminal remains responsive and shows the answer only after the complete decision is durable. An interrupted response leaves no partial answer on screen.
- Display an answer containing a long explanation and a fenced Bash example. The explanation gains clause breaks, and the command retains its original characters and indentation.
- Replay the answer in a narrower terminal. The prose fits the new width, the command stays literal, and the stored answer still matches the original reply.
- Narrow a nested block quote containing a long sentence and a fenced example. Wrapped prose retains its quote depth, the example retains its indentation, and widening the terminal preserves the author’s explicit breaks.
- Copy that quotation before and after resizing. Both copies match the original Markdown, including its quote markers and fences.
