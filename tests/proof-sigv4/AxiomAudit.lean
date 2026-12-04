import Blob.Proof.SigV4
import Lean

open Lean Elab Command

private def auditedTheorems : List Name :=
  [ `Blob.Proof.SigV4.sortPairs_sorted_permutation
  , `Blob.SigV4.sortPairs_perm
  , `Blob.SigV4.sortPairs_pairwise
  , `Blob.Proof.SigV4.signature_hmac_derivation
  , `Blob.Proof.SigV4.canonicalQuery_sorted_permutation
  , `Blob.Proof.SigV4.canonicalHeaders_exact
  , `Blob.Proof.SigV4.signature_deterministic
  , `Blob.Proof.SigV4.sigv4Presign_exact
  , `Blob.Proof.SigV4.presignGet_exact
  , `Blob.Proof.SigV4.presignPut_exact
  , `Blob.Proof.SigV4.signRequest_authorization_exact
  ]

private def allowedAxioms : List Name :=
  [`propext, `Classical.choice, `Quot.sound]

run_cmd do
  if auditedTheorems.isEmpty then
    throwError "SigV4 axiom audit has no theorem declarations to inspect"
  let env ← getEnv
  for name in auditedTheorems do
    let some info := env.find? name
      | throwError "SigV4 axiom audit cannot find declaration {name}"
    unless info.isTheorem do
      throwError "SigV4 axiom audit target {name} is not a theorem"
    let axioms ← Lean.collectAxioms name
    let unexpected := axioms.filter fun axName => !allowedAxioms.contains axName
    unless unexpected.isEmpty do
      throwError "SigV4 theorem {name} uses unapproved axioms {unexpected}"
    logInfo m!"PASS axiom audit {name}: {axioms}"
  let privateHelperSuffixes :=
    [ "stringLt_irrefl"
    , "stringLt_trans"
    , "stringLt_eq_of_false"
    , "stringLt_gt_of_false"
    , "pairLt_trans"
    , "pairLt_gt_of_false"
    , "perm_insertPair"
    , "pairwise_insertPair"
    ]
  for suffix in privateHelperSuffixes do
    let targets := env.constants.toList.filterMap fun (name, info) =>
      let fromSigV4 := (name.toString.splitOn "_private.Blob.SigV4.").length > 1
      let matchesSuffix :=
        match name with
        | Name.str _ component => component == suffix
        | _ => false
      if fromSigV4 && matchesSuffix then some (name, info) else none
    unless targets.length == 1 do
      throwError "SigV4 audit expected one private theorem ending in {suffix}, found {targets.length}"
    for (name, info) in targets do
      unless info.isTheorem do
        throwError "SigV4 private audit target {name} is not a theorem"
      let axioms ← Lean.collectAxioms name
      let unexpected := axioms.filter fun axName => !allowedAxioms.contains axName
      unless unexpected.isEmpty do
        throwError "SigV4 private theorem {name} uses unapproved axioms {unexpected}"
      if suffix == "pairLt_trans" then
        let generated := env.constants.toList.filterMap fun (auxName, auxInfo) =>
          let fromSigV4 := (auxName.toString.splitOn "_private.Blob.SigV4.").length > 1
          let generatedPairAux :=
            (auxName.toString.splitOn "pairLt_trans._simp_1_2").length > 1
          if fromSigV4 && generatedPairAux then some (auxName, auxInfo) else none
        unless generated.length == 1 do
          throwError "SigV4 audit expected the generated pairLt_trans auxiliary, found {generated.length}"
        for (auxName, auxInfo) in generated do
          unless auxInfo.isTheorem do
            throwError "SigV4 generated auxiliary {auxName} is not a theorem"
          let auxAxioms ← Lean.collectAxioms auxName
          let auxUnexpected := auxAxioms.filter fun axName => !allowedAxioms.contains axName
          unless auxUnexpected.isEmpty do
            throwError "SigV4 generated auxiliary {auxName} uses unapproved axioms {auxUnexpected}"
          logInfo m!"PASS axiom audit private {name} (generated auxiliary {auxName}: {auxAxioms}): {axioms}"
      else
        logInfo m!"PASS axiom audit private {name}: {axioms}"

#print axioms Blob.Proof.SigV4.sortPairs_sorted_permutation
#print axioms Blob.SigV4.sortPairs_perm
#print axioms Blob.SigV4.sortPairs_pairwise
#print axioms Blob.Proof.SigV4.signature_hmac_derivation
#print axioms Blob.Proof.SigV4.canonicalQuery_sorted_permutation
#print axioms Blob.Proof.SigV4.canonicalHeaders_exact
#print axioms Blob.Proof.SigV4.signature_deterministic
#print axioms Blob.Proof.SigV4.sigv4Presign_exact
#print axioms Blob.Proof.SigV4.presignGet_exact
#print axioms Blob.Proof.SigV4.presignPut_exact
#print axioms Blob.Proof.SigV4.signRequest_authorization_exact
