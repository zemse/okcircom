pragma circom 2.2.3;

// A constraint through an unknown index of a variable array (T20462).
template RejectArrayUnknownIndexConstraint() {
    signal input a;
    signal output o;
    var v[3] = [1, 2, 3];
    o <== v[a];
}

component main = RejectArrayUnknownIndexConstraint();
