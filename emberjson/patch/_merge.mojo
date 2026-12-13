from emberjson import Value, Object


def merge_patch(mut target: Value, patch: String) raises:
    merge_patch(target, Value(parse_string=patch))


def merge_patch(mut target: Value, patch: Value) raises:
    """Applies a JSON Merge Patch (RFC 7396, which obsoletes RFC 7386) to
    the target value. The target is modified in place.
    """
    match patch:
        case .object(ref patch_obj):
            _merge_object(target, patch_obj)
        case _:
            # If the patch is not an object, it replaces the target.
            target = patch.copy()


def _merge_object(mut target: Value, patch_obj: Object) raises:
    if not target.is_object():
        target = Value(Object())

    for key in patch_obj.keys():
        ref patch_val = patch_obj[key]
        match target:
            case .object(ref target_obj):
                if patch_val.is_null():
                    if key in target_obj:
                        target_obj.pop(key)
                else:
                    # RFC 7396 §2: Target[Name] = MergePatch(Target[Name],
                    # Value). An absent member is "undefined"; seed it with
                    # null so the recursion sees a non-object and applies the
                    # same rules (nulls inside the patch subtree are
                    # directives, not data).
                    if key not in target_obj:
                        target_obj[key] = Value()
                    merge_patch(target_obj[key], patch_val)
            case _:
                pass
