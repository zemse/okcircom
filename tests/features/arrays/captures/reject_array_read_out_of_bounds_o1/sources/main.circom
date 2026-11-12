pragma circom 2.2.3;

// Reading one past the end of an inline-initialized variable array.
template RejectArrayReadOutOfBounds() {
    signal input a;
    signal output o;
    var v[3] = [1, 2, 3];
    o <== a * v[3];
}

component main = RejectArrayReadOutOfBounds();
