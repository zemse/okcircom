pragma circom 2.2.3;

template Inner(k) {
    signal input in;
    signal output out;
    signal square;
    square <== in * in;
    out <== square + k;
}
