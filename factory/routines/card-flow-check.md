The agent context map and the card flow diagram are generated artifacts: code main and the live policy tree produce their bytes, and what the design repository holds must match. Regenerate both and byte-diff them against the design repository's committed state.

Work from the current main of the code repository with the live policy tree. Run the generator once; it writes both artifacts:

    go run ./cmd/agentdoc -out <design>/docs/agents -flow <design>/docs/spec-driven.md -policy <infra>/factory -opencode "$OPENCODE_RECORD_BIN"

The map lands under docs/agents/ and the card flow between the card-flow markers of docs/spec-driven.md; everything between those markers is the generator's, the prose around them is not yours to touch. The byte-diff of both against the design repository's clone says whether anything moved.

A diff means the committed artifacts are behind the code: the pages and the block you generated are the fix. Open the design repository's pull request with the refreshed bytes and the generated commit SHA in its title line, as the map's own commits do. No diff means current: end the session with "no change" and nothing else.

The generator's loud refusal — a stage, state or gate the code names that its tables cannot word — is the one case to write freely: name the new shape in your summary and leave the tables alone, since their words are a design decision that needs the user's OK. The refusals of the pins test mean the same: name the pin the generator asked for, write nothing new.
