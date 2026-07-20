%% NOTE: certificate trust and identity parsing stay at the Erlang crypto boundary.
%% 证书信任与身份解析保留在 Erlang 加密边界。
-module(certificate_ffi).

-include_lib("public_key/include/public_key.hrl").

-export([
    identity_from_der/1,
    approval_identity_from_der/1,
    fingerprint_from_der/1,
    is_revoked/2,
    load_revocations/1,
    verify_reviewer_signature/6
]).

-define(KEY_CLASS_OID, {1,3,6,1,4,1,57264,1,1}).
-define(NODE_CLASS_OID, {1,3,6,1,4,1,57264,1,2}).
-define(ED25519_OID, {1,3,101,112}).

%% Summary: extract a non-secret M0 identity from a DER certificate.
%% 从 DER 证书提取非机密的 M0 身份。
identity_from_der(Certificate) ->
    identity_from_der(Certificate, false).

%% Summary: the 9P approval channel additionally accepts the reserved emergency class.
%% 仅 9P 批准通道额外接受预留的 emergency 类别。
approval_identity_from_der(Certificate) ->
    identity_from_der(Certificate, true).

identity_from_der(Certificate, AllowEmergency) ->
    try decode_certificate(Certificate) of
        #'OTPCertificate'{tbsCertificate = Tbs} ->
            case identity_from_tbs(Tbs) of
                {ok, Name, KeyClass, NodeClass} when
                    KeyClass =:= <<"operations">>; KeyClass =:= <<"development">>
                ->
                    {ok, {Name, KeyClass, NodeClass}};
                {ok, Name, <<"emergency">>, NodeClass} when AllowEmergency =:= true ->
                    {ok, {Name, <<"emergency">>, NodeClass}};
                {ok, _, _, _} ->
                    {error, <<"certificate key class is unavailable during M0">>};
                error ->
                    {error, <<"certificate identity extensions are invalid">>}
            end
    catch
        _:_ -> {error, <<"certificate cannot be decoded">>}
    end.

%% Summary: hash the public DER certificate into the stored lowercase SHA-256 identity.
%% 对公开 DER 证书计算 SHA-256，得到存储用小写十六进制身份。
fingerprint_from_der(Certificate) when is_binary(Certificate) ->
    string:lowercase(binary:encode_hex(crypto:hash(sha256, Certificate))).

%% Summary: test whether a DER certificate serial occurs in the loaded static list.
%% 检查 DER 证书序列号是否存在于已加载的静态列表中。
is_revoked(Certificate, RevokedSerials) ->
    try decode_certificate(Certificate) of
        #'OTPCertificate'{tbsCertificate = #'OTPTBSCertificate'{serialNumber = Serial}} ->
            maps:is_key(Serial, RevokedSerials)
    catch
        _:_ -> true
    end.

%% Summary: load hexadecimal serials into an in-memory lookup map.
%% 将十六进制序列号加载为内存查找表。
load_revocations(Path) ->
    case file:read_file(Path) of
        {ok, Contents} -> parse_revocations(Contents, #{});
        {error, _} -> {error, <<"could not read revocation list">>}
    end.

%% Summary: validate a reviewer certificate chain, revocation state, and Ed25519 signature.
%% 校验 reviewer 证书链、吊销状态与 Ed25519 签名。
verify_reviewer_signature(Directory, CaPath, RevocationPath, Reviewers, Payload, Signature) ->
    case {read_ca(CaPath), load_revocations(RevocationPath)} of
        {{ok, CaDer}, {ok, RevokedSerials}} ->
            Identities = binary:split(Reviewers, <<",">>, [global]),
            verify_any_reviewer(
                Identities, Directory, CaDer, RevokedSerials, Payload, Signature
            );
        _ ->
            {error, nil}
    end.

verify_any_reviewer([], _, _, _, _, _) ->
    {error, nil};
verify_any_reviewer([Encoded | Rest], Directory, CaDer, Revoked, Payload, Signature) ->
    Identity = string:trim(Encoded),
    case verify_one_reviewer(Identity, Directory, CaDer, Revoked, Payload, Signature) of
        ok -> {ok, nil};
        error -> verify_any_reviewer(Rest, Directory, CaDer, Revoked, Payload, Signature)
    end.

verify_one_reviewer(Identity, Directory, CaDer, Revoked, Payload, Signature) ->
    case is_valid_identity(Identity) of
        false -> error;
        true ->
            Path = filename:join(Directory, <<Identity/binary, "-cert.pem">>),
            case file:read_file(Path) of
                {ok, Pem} ->
                    verify_reviewer_certificate(Pem, Identity, CaDer, Revoked, Payload, Signature);
                {error, _} -> error
            end
    end.

verify_reviewer_certificate(Pem, Identity, CaDer, Revoked, Payload, Signature) ->
    try public_key:pem_decode(Pem) of
        [{'Certificate', Der, not_encrypted}] ->
            Verified = public_key:pkix_path_validation(CaDer, [Der], []),
            case {Verified, is_revoked(Der, Revoked), identity_from_der(Der)} of
                {{ok, _}, false, {ok, {Identity, _, _}}} ->
                    verify_ed25519(Der, Payload, Signature);
                _ -> error
            end;
        _ -> error
    catch
        _:_ -> error
    end.

verify_ed25519(Der, Payload, Signature) ->
    try public_key:pkix_decode_cert(Der, otp) of
        #'OTPCertificate'{tbsCertificate = #'OTPTBSCertificate'{
            subjectPublicKeyInfo = #'OTPSubjectPublicKeyInfo'{
                algorithm = #'PublicKeyAlgorithm'{algorithm = ?ED25519_OID},
                subjectPublicKey = #'ECPoint'{point = PublicKey}
            }
        }} ->
            case crypto:verify(eddsa, none, Payload, Signature, [PublicKey, ed25519]) of
                true -> ok;
                false -> error
            end;
        _ -> error
    catch
        _:_ -> error
    end.

decode_certificate(#'OTPCertificate'{} = Certificate) ->
    Certificate;
decode_certificate(Der) ->
    public_key:pkix_decode_cert(Der, otp).

identity_from_tbs(#'OTPTBSCertificate'{
    subject = {rdnSequence, Subject},
    extensions = Extensions
}) when is_list(Extensions) ->
    case {
        common_name(Subject),
        extension_value(?KEY_CLASS_OID, Extensions),
        extension_value(?NODE_CLASS_OID, Extensions)
    } of
        {{ok, Name}, {ok, KeyClass}, {ok, NodeClass}} when
            byte_size(Name) > 0, byte_size(NodeClass) > 0
        ->
            case {is_valid_identity(Name), is_valid_identity(NodeClass)} of
                {true, true} -> {ok, Name, KeyClass, NodeClass};
                _ -> error
            end;
        _ -> error
    end;
identity_from_tbs(_) ->
    error.

common_name(Subject) ->
    Attributes = lists:flatten(Subject),
    case lists:keyfind({2,5,4,3}, #'AttributeTypeAndValue'.type, Attributes) of
        #'AttributeTypeAndValue'{value = {utf8String, Name}} when is_binary(Name) -> {ok, Name};
        #'AttributeTypeAndValue'{value = {printableString, Name}} when is_binary(Name) -> {ok, Name};
        _ -> error
    end.

extension_value(Oid, Extensions) ->
    case lists:keyfind(Oid, #'Extension'.extnID, Extensions) of
        #'Extension'{extnValue = Value} when is_binary(Value) -> {ok, Value};
        _ -> error
    end.

is_valid_identity(Value) when not is_binary(Value); byte_size(Value) =:= 0; byte_size(Value) > 63 ->
    false;
is_valid_identity(Value) ->
    Bytes = binary:bin_to_list(Value),
    ValidCharacters = lists:all(fun(Byte) ->
        (Byte >= $a andalso Byte =< $z) orelse
        (Byte >= $A andalso Byte =< $Z) orelse
        (Byte >= $0 andalso Byte =< $9) orelse
        Byte =:= $- orelse Byte =:= $.
    end, Bytes),
    ValidCharacters andalso
        binary:at(Value, 0) =/= $- andalso binary:at(Value, 0) =/= $. andalso
        binary:at(Value, byte_size(Value) - 1) =/= $- andalso
        binary:at(Value, byte_size(Value) - 1) =/= $. andalso
        binary:match(Value, <<"..">>) =:= nomatch.

read_ca(Path) ->
    case file:read_file(Path) of
        {ok, Pem} ->
            try public_key:pem_decode(Pem) of
                [{'Certificate', Der, not_encrypted}] -> {ok, Der};
                _ -> {error, <<"CA certificate is invalid">>}
            catch
                _:_ -> {error, <<"CA certificate is invalid">>}
            end;
        {error, _} -> {error, <<"could not read CA certificate">>}
    end.

parse_revocations(Contents, Initial) ->
    Lines = binary:split(Contents, <<"\n">>, [global]),
    try lists:foldl(fun parse_revocation/2, Initial, Lines) of
        Revoked -> {ok, Revoked}
    catch
        _:_ -> {error, <<"revocation list contains an invalid serial">>}
    end.

parse_revocation(<<>>, Acc) ->
    Acc;
parse_revocation(Line, Acc) ->
    true = byte_size(Line) =< 32,
    true = lists:all(fun is_hex_digit/1, binary:bin_to_list(Line)),
    Serial = binary_to_integer(Line, 16),
    Acc#{Serial => true}.

is_hex_digit(Byte) ->
    (Byte >= $0 andalso Byte =< $9) orelse
        (Byte >= $a andalso Byte =< $f) orelse
        (Byte >= $A andalso Byte =< $F).
