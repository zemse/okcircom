pragma circom 2.2.3;

template Square() {
    signal input in;
    signal output out;
    out <== in * in;
}
