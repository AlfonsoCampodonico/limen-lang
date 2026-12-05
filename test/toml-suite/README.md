The TOML 1.0 cases of toml-test (https://github.com/toml-lang/toml-test,
commit 96fd088448ec0f4d9f061c730ed7854399c46faf), the files listed in
`files-toml-1.0.0`, under its MIT license (LICENSE). Each `valid/*.toml`
has a `.json` beside it with the values it holds, each tagged with its
type; each `invalid/*.toml` must be refused. test/test_limen.ml reads
them all through std/toml ("toml-suite").
