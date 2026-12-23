defmodule DebtCeiling.Policy.Signal do
  @moduledoc false
  # The signal policy: the source decides what is a violation.
  #
  # A finding violates when `finding.violation == true`. The outcome's `total` is the number of
  # violating findings and its `findings` are every finding given.

  alias DebtCeiling.Policy.Tier
  alias DebtCeiling.{Finding, Outcome, Rule}

  @doc "Judges `findings`; any violating finding is a violation at the rule's tier."
  @spec evaluate(Rule.t(), [Finding.t()]) :: Outcome.t()
  def evaluate(%Rule{} = rule, findings) do
    violations = Enum.count(findings, &(&1.violation == true))

    %Outcome{
      rule: rule.name,
      policy: rule.policy,
      tier: rule.tier,
      status: Tier.status(rule.tier, violations > 0),
      violation: violations > 0,
      reasons: if(violations > 0, do: [:violation], else: []),
      total: violations,
      findings: findings
    }
  end
end
