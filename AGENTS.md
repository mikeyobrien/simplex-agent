# Testing

- Test observable behavior through the smallest interface that exposes it. Name each test for the scenario and the outcome a caller relies on. A refactor that preserves that behavior should keep the test green.
- Base expected results on the documented behavior. Avoid tautological tests that compare a value with itself, compute the expectation with the production logic under test, or only confirm that a mock returns its configured value.
- Use fakes to control inputs and failures. Assert what the agent does in response. For example, have a scripted model answer with a Markdown Bash example, then verify the terminal displays it verbatim and the command never runs.
- Before adding a test, identify a plausible bug that would make its assertion fail. For crash recovery, interrupt a final append, reopen the log, and verify that previously acknowledged events retain their original offsets and order.
