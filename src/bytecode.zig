//! Public bytecode facade. Implementations follow schema -> generator / VM.
const types = @import("bytecode_types.zig");
const generator = @import("bytecode_generator.zig");
const vm = @import("bytecode_vm.zig");

/// Instruction set the generator emits and the VM dispatches on.
pub const Opcode = types.Opcode;
/// One opcode with its 32-bit operand.
pub const Instruction = types.Instruction;
/// One declared parameter of a compiled macro.
pub const MacroParam = types.MacroParam;
/// A macro compiled into a template's bytecode.
pub const MacroInfo = types.MacroInfo;
/// A compiled template: instructions plus the pools they index.
pub const Bytecode = types.Bytecode;
/// Cached bytecode keyed by template name and source checksum.
pub const BytecodeCacheEntry = types.BytecodeCacheEntry;
/// Lowers a template AST to `Bytecode`.
pub const BytecodeGenerator = generator.BytecodeGenerator;
/// The `{% call %}` body handed to a macro invoked through the VM.
pub const CallerInfo = vm.CallerInfo;
/// Stack machine that executes `Bytecode` against a render context.
pub const BytecodeVM = vm.BytecodeVM;
