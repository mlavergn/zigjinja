//! Legacy lexer error set, kept for backward compatibility.
//!
//! The real error taxonomy is `exceptions.zig`; nothing new belongs here.

/// Lexer failures from before the exceptions system: an unclosed comment, an
/// unclosed expression, and a tag that cannot be parsed.
///
/// Legacy error types for backward compatibility. These will be migrated to the
/// new exceptions system.
pub const SyntaxError = error{ CommentNotClosed, ExpressionNotClosed, TagNotParsable };
