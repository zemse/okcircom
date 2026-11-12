pragma circom 2.2.3;

// A store through an unknown index targets the whole signal, so the value is checked against its
// leading length (2), not the addressed row (3).
template RejectArrayUnknownWriteShape() {
    signal input i;
    signal input a;
    signal output p[2][3];
    p[i] <-- [a, a, a];
}

component main = RejectArrayUnknownWriteShape();
