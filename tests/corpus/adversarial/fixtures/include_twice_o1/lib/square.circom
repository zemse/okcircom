pragma circom 2.2.3;

template Square() {
    signal input x;
    signal output y;
    y <== x * x;
}
