Looking for the Ruby gem? See the [master branch](https://github.com/bglusman/debt_ceiling/tree/master).

# DebtCeiling

`debt_ceiling` keeps technical debt in an Elixir project from growing, and makes it shrink on purpose. Its
core is a ratchet: for each rule, the amount of debt may fall but never rise. Credo checks, structure
analysis, git history and debt declared on functions are all sources of findings that feed the ratchet or
an advisory.

## Installation

```elixir
def deps do
  [
    {:debt_ceiling, "~> 0.1", only: [:dev, :test], runtime: false}
  ]
end
```
