/// Renderer for Gleam Code IR -> source text.
/// Pure function: takes IR, produces String. No IO.
import gleam/list
import gleam/option.{None, Some}
import gleam/string
import oaspec/internal/codegen/context
import oaspec/internal/codegen/ir.{
  type Declaration, type Module, type TypeDef, EnumType, RecordType, TypeAlias,
  UnionType, VariantDefault, VariantEmpty, VariantWithHeaders, VariantWithType,
  VariantWithTypeAndHeaders,
}
import oaspec/internal/util/string_extra as se

/// Render a complete IR Module to a Gleam source string.
pub fn render(module: Module) -> String {
  let header =
    se.file_header(context.version)
    |> se.imports(ir.module_imports(module))
  list.fold(ir.module_declarations(module), header, render_declaration)
  |> se.to_string
}

/// Render a single declaration (doc comment + type definition).
fn render_declaration(
  sb: se.StringBuilder,
  decl: Declaration,
) -> se.StringBuilder {
  let sb = case ir.declaration_doc(decl) {
    Some(doc) -> sb |> se.doc_comment(doc)
    None -> sb
  }
  render_type_def(sb, ir.declaration_type_def(decl))
}

/// Render a type definition to Gleam source.
fn render_type_def(
  sb: se.StringBuilder,
  type_def: TypeDef,
) -> se.StringBuilder {
  case type_def {
    TypeAlias(name:, target:) ->
      sb
      |> se.line("pub type " <> name <> " = " <> target)
      |> se.blank_line()

    RecordType(name:, fields:) -> {
      let fields =
        list.map(fields, fn(field) { field.name <> ": " <> field.type_expr })
      render_variants(sb, name, [constructor(name, fields)])
    }

    UnionType(name:, variants:) ->
      render_variants(sb, name, list.map(variants, render_variant))

    EnumType(name:, variants:) -> render_variants(sb, name, variants)
  }
}

fn render_variants(
  sb: se.StringBuilder,
  name: String,
  variants: List(String),
) -> se.StringBuilder {
  let sb = sb |> se.line("pub type " <> name <> " {")
  list.fold(variants, sb, fn(sb, variant) { se.indent(sb, 1, variant) })
  |> se.line("}")
  |> se.blank_line()
}

fn render_variant(variant: ir.Variant) -> String {
  case variant {
    VariantEmpty(name:) -> name
    VariantWithType(name:, inner_type:) -> constructor(name, [inner_type])
    VariantWithHeaders(name:, headers_type:) ->
      constructor(name, [headers_type])
    VariantWithTypeAndHeaders(name:, inner_type:, headers_type:) ->
      constructor(name, [inner_type, headers_type])
    VariantDefault(name:, inner_type:, headers_type:) ->
      constructor(name, ["Int", ..option.values([inner_type, headers_type])])
  }
}

fn constructor(name: String, fields: List(String)) -> String {
  name <> "(" <> string.join(fields, ", ") <> ")"
}
