# Validate a document against schema/otter-status.schema.json.
#
#   jq -n --slurpfile s schema/otter-status.schema.json \
#         --slurpfile d document.json -f tests/schema-check.jq
#
# Prints "ok" or one "<path>: <problem>" line per violation, then "invalid".
# It is a jq program rather than a schema library because makepkg's check()
# runs these tests with the package's own dependencies (bash, jq) and nothing
# else: the schema file stays the single source of truth and the test does not
# grow a package that only exists to be a test dependency.
#
# Supported keywords: type (a string or a list), required, properties,
# additionalProperties (false or a schema), items, enum, minimum, maximum,
# pattern. That is every keyword this schema uses; an unknown keyword is
# ignored by design, so the schema may carry prose ($comment, description)
# freely.
def jtype:
    if . == null then "null"
    elif type == "boolean" then "boolean"
    elif type == "number" then (if . == (. | floor) then "integer" else "number" end)
    elif type == "string" then "string"
    elif type == "array" then "array"
    else "object" end;

def type_ok($v; $t): ($v | jtype) as $j | ($j == $t) or ($t == "number" and $j == "integer");

def errs($s; $path):
    . as $v
    | if ($s | type) != "object" then empty else
      [
        (if $s.type != null then
            ($s.type | if type == "array" then . else [.] end) as $ts
            | if any($ts[]; type_ok($v; .)) then empty
              else "\($path): \($v | jtype), the schema wants \($ts | join(" or "))"
              end
         else empty end),

        (if $s.enum != null then
            if any($s.enum[]; . == $v) then empty
            else "\($path): \($v | tojson) is not one of \($s.enum | tojson)"
            end
         else empty end),

        (if ($s.pattern != null) and (($v | jtype) == "string") then
            if ($v | test($s.pattern)) then empty
            else "\($path): \($v | tojson) does not match \($s.pattern)"
            end
         else empty end),

        (if ($s.minimum != null) and (($v | jtype) == "integer" or ($v | jtype) == "number") then
            if $v >= $s.minimum then empty else "\($path): \($v) is below \($s.minimum)" end
         else empty end),

        (if ($s.maximum != null) and (($v | jtype) == "integer" or ($v | jtype) == "number") then
            if $v <= $s.maximum then empty else "\($path): \($v) is above \($s.maximum)" end
         else empty end),

        (if ($v | jtype) == "object" then
            ( ($s.required // [])[]
              | . as $k
              | select(($v | has($k)) | not)
              | "\($path): missing required member \($k)" ),
            ( ($s.properties // {}) as $props
              | $v
              | to_entries[]
              | .key as $k
              | .value as $val
              | (if ($props | has($k)) then $props[$k]
                 elif ($s | has("additionalProperties")) then $s.additionalProperties
                 else true end) as $sub
              | if $sub == true then empty
                elif $sub == false then "\($path): unexpected member \($k)"
                else $val | errs($sub; "\($path).\($k)")
                end )
         else empty end),

        (if (($v | jtype) == "array") and ($s.items != null) then
            ($v | to_entries[] | .key as $i | .value | errs($s.items; "\($path)[\($i)]"))
         else empty end)
      ]
      | .[]
    end;

[ $d[0] | errs($s[0]; "$") ] as $errors
| if ($errors | length) == 0 then "ok" else ($errors | .[]), "invalid" end
