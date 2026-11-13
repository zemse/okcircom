pragma circom 2.2.3;

// Several variables per declaration, uninitialized variables, identifiers with `$` and `_`, hex and oversized literals.
template Vars() {
    signal input x;
    signal output o[6];
    var a = 3, b, c = 0x10;
    b = a + c;
    var big = 21888242871839275222246405745257275088548364400416034343698204186575808495620;
    var $d = 7, _e1 = 0xab, f$ = 2;
    var neg = -5;
    o[0] <== a * x;
    o[1] <== b * x;
    o[2] <== big * x;
    o[3] <== ($d + _e1) * x;
    o[4] <== neg * x;
    o[5] <== f$ * x;
}

component main = Vars();
