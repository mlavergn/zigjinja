//! What a registered filter, test, or function receives ahead of its value.

/// Pass argument type for decorators.
///
/// Determines what should be passed as the first argument to filters/tests/functions,
/// mirroring Jinja2's `pass_context` / `pass_eval_context` / `pass_environment`.
pub const PassArg = enum {
    /// Nothing extra; the callable sees only its value and arguments.
    none,
    /// The active render `Context`.
    context,
    /// The evaluation context, as Jinja2's `pass_eval_context`.
    eval_context,
    /// The owning `Environment`.
    environment,
};
