pragma circom 2.2.3;

// No inputs: the reference runs main from init, before reading any input name.
template NoInputs() {
    signal output o;
    o <-- 7;
    o === 7;
}

component main = NoInputs();
