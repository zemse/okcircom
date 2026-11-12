pragma circom 2.2.3;

template RejectIndexOutOfBounds() {
    signal input a[2];
    signal output o;
    o <== a[0] * a[2];
}

component main = RejectIndexOutOfBounds();
