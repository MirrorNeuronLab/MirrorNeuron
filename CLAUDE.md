@AGENTS.md

<!-- Rules for every coding agent go in AGENTS.md. Keep only Claude Code rules here. -->

## Claude Code

- Search `SPEC.md` headings with `grep -n '^##' SPEC.md` and read only the sections you
  need.
- Use plan mode before changing a proto, a persisted record, delivery semantics or
  recovery.
- Run the full `mix test` in the background. Run the test file you are working on in the
  foreground.
- Never edit `lib/mirror_neuron/grpc/generated/` by hand. Run the generate script.
