import 'tool_models.dart';

/// Result of validating one [AgentToolCall] before execution.
class ToolCallValidation {
  const ToolCallValidation.valid() : errors = const [];

  const ToolCallValidation.invalid(this.errors);

  final List<String> errors;

  bool get isValid => errors.isEmpty;

  String get message => errors.join('; ');

  @override
  String toString() =>
      isValid ? 'ToolCallValidation(valid)' : 'ToolCallValidation($message)';
}

/// Provider-neutral, deliberately small JSON-Schema validator for tool calls.
///
/// It is not a general JSON Schema implementation: it checks exactly what a
/// model-produced tool call needs before Gerald is willing to run it — a legal
/// tool name, well-formed JSON arguments, and the `required` / basic `type`
/// constraints the daemon advertises. The Python daemon performs authoritative
/// validation; this layer exists so malformed calls become honest error
/// results instead of reaching the machine.
class ToolSchemaValidator {
  const ToolSchemaValidator();

  /// Legal MCP / provider-safe tool name: lowercase snake case, one prefix.
  static final RegExp toolNamePattern = RegExp(r'^[A-Za-z][A-Za-z0-9_\-]*$');

  bool isValidToolName(String name) => toolNamePattern.hasMatch(name);

  /// Validates [call] against the catalogue of known [specs].
  ///
  /// An unknown tool name is an error: an unknown tool is `highRisk` for
  /// approval purposes, but it is also not something Gerald will dispatch.
  ToolCallValidation validateCall({
    required AgentToolCall call,
    required List<AgentToolSpec> specs,
  }) {
    final errors = <String>[];
    if (!isValidToolName(call.name)) {
      errors.add('invalid tool name "${call.name}"');
    }
    final parseError = call.parseError;
    if (parseError != null) {
      errors.add(parseError);
    }
    AgentToolSpec? spec;
    for (final candidate in specs) {
      if (candidate.name == call.name) {
        spec = candidate;
        break;
      }
    }
    if (spec == null) {
      errors.add('unknown tool "${call.name}"');
      return ToolCallValidation.invalid(errors);
    }
    if (parseError == null) {
      errors.addAll(validateArguments(call.arguments, spec.inputSchema));
    }
    return errors.isEmpty
        ? const ToolCallValidation.valid()
        : ToolCallValidation.invalid(errors);
  }

  /// Validates [arguments] against a tool's `inputSchema`.
  ///
  /// Returns a list of human-readable problems; empty means valid.
  List<String> validateArguments(
    Map<String, Object?> arguments,
    Map<String, Object?> inputSchema,
  ) {
    final errors = <String>[];
    final rootType = inputSchema['type'];
    if (rootType is String && rootType != 'object') {
      // A tool schema that is not an object cannot receive arguments.
      errors.add('tool schema root type must be "object", got "$rootType"');
      return errors;
    }
    _validateObject(arguments, inputSchema, path: 'arguments', errors: errors);
    return errors;
  }

  void _validateObject(
    Map<String, Object?> value,
    Map<String, Object?> schema, {
    required String path,
    required List<String> errors,
  }) {
    final required = schema['required'];
    if (required is List) {
      for (final key in required) {
        if (key is! String) continue;
        if (!value.containsKey(key) || value[key] == null) {
          errors.add('$path.$key is required');
        }
      }
    }
    final properties = schema['properties'];
    final propertySchemas = <String, Map<String, Object?>>{};
    if (properties is Map) {
      for (final entry in properties.entries) {
        final name = '${entry.key}';
        final propertySchema = entry.value;
        if (propertySchema is Map) {
          propertySchemas[name] = {
            for (final e in propertySchema.entries) '${e.key}': e.value,
          };
        }
      }
    }
    for (final entry in value.entries) {
      if (entry.value == null) continue;
      final propertySchema = propertySchemas[entry.key];
      if (propertySchema != null) {
        _validateValue(
          entry.value,
          propertySchema,
          path: '$path.${entry.key}',
          errors: errors,
        );
        continue;
      }
      if (schema['additionalProperties'] == false) {
        errors.add('$path.${entry.key} is not a known argument');
      }
    }
  }

  void _validateValue(
    Object? value,
    Map<String, Object?> schema, {
    required String path,
    required List<String> errors,
  }) {
    final expectedType = schema['type'];
    if (expectedType is String) {
      if (!_matchesType(value, expectedType)) {
        errors.add(
          '$path must be $expectedType, got ${_jsonTypeName(value)}',
        );
        return; // Type mismatch makes deeper checks meaningless.
      }
    } else if (expectedType is List) {
      final types = [
        for (final t in expectedType)
          if (t is String) t,
      ];
      if (types.isNotEmpty && !types.any((t) => _matchesType(value, t))) {
        errors.add(
          '$path must be one of ${types.join('/')}, got ${_jsonTypeName(value)}',
        );
        return;
      }
    }

    final enumValues = schema['enum'];
    if (enumValues is List && enumValues.isNotEmpty) {
      final matched = enumValues.any((candidate) => _deepEquals(candidate, value));
      if (!matched) {
        errors.add('$path must be one of the allowed values');
      }
    }

    if (value is String) {
      final minLength = schema['minLength'];
      if (minLength is int && value.length < minLength) {
        errors.add('$path must be at least $minLength characters');
      }
    }

    if (value is num) {
      final minimum = schema['minimum'];
      if (minimum is num && value < minimum) {
        errors.add('$path must be >= $minimum');
      }
      final maximum = schema['maximum'];
      if (maximum is num && value > maximum) {
        errors.add('$path must be <= $maximum');
      }
    }

    if (value is List) {
      final items = schema['items'];
      if (items is Map) {
        final itemSchema = {
          for (final e in items.entries) '${e.key}': e.value,
        };
        for (var i = 0; i < value.length; i++) {
          _validateValue(
            value[i],
            itemSchema,
            path: '$path[$i]',
            errors: errors,
          );
        }
      }
    }

    if (value is Map) {
      _validateObject(
        {for (final e in value.entries) '${e.key}': e.value},
        schema,
        path: path,
        errors: errors,
      );
    }
  }

  bool _matchesType(Object? value, String type) {
    switch (type) {
      case 'object':
        return value is Map;
      case 'array':
        return value is List;
      case 'string':
        return value is String;
      case 'boolean':
        return value is bool;
      case 'integer':
        return value is int || (value is num && value == value.truncate());
      case 'number':
        return value is num;
      case 'null':
        return value == null;
      default:
        // An unknown type keyword is not a reason to reject a call.
        return true;
    }
  }

  bool _deepEquals(Object? a, Object? b) {
    if (a == b) return true;
    if (a is List && b is List) {
      if (a.length != b.length) return false;
      for (var i = 0; i < a.length; i++) {
        if (!_deepEquals(a[i], b[i])) return false;
      }
      return true;
    }
    if (a is Map && b is Map) {
      if (a.length != b.length) return false;
      for (final key in a.keys) {
        if (!b.containsKey(key)) return false;
        if (!_deepEquals(a[key], b[key])) return false;
      }
      return true;
    }
    return false;
  }

  String _jsonTypeName(Object? value) {
    if (value == null) return 'null';
    if (value is bool) return 'boolean';
    if (value is int) return 'integer';
    if (value is num) return 'number';
    if (value is String) return 'string';
    if (value is List) return 'array';
    if (value is Map) return 'object';
    return '${value.runtimeType}';
  }
}
