pragma circom 2.2.3;

// Writes through unknown indexes: a variable loses every known value; a signal store counts as
// assigning the whole signal.
template UnknownIndexWrites() {
    signal input i;
    signal input a;
    signal output o[3];
    signal output p[2][2];
    signal output q;
    var v[3] = [1, 2, 3];
    v[i] = 7;
    o[i] <-- a;
    p[i] <-- [a, a + 1];
    q <-- v[0] + v[2];
    q * a === o[0] + p[1][1];
}

component main = UnknownIndexWrites();
