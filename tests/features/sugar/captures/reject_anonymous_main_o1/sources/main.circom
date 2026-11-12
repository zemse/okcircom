pragma circom 2.2.3;

// The main component cannot be anonymous.
template Mul() {
    signal input y;
    signal input x;
    signal output o;
    o <== x * y;
}


component main = Mul()(1, 2);
