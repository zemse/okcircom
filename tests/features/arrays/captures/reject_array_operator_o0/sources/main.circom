pragma circom 2.2.3;

// Arithmetic on a whole inline array (T2028).
template RejectArrayOperator() {
    signal input a;
    signal output o;
    var v[2] = [a, 2] + 1;
    o <== a;
}

component main = RejectArrayOperator();
