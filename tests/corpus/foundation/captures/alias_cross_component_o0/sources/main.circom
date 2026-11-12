pragma circom 2.2.3;

// O1 adversarial: alias clusters that cross component boundaries and reach protected main signals.
// The public input p and output x share one cluster through four subcomponent signals, so O1 keeps
// the retained equality between the two protected signals; q is a private input aliased to the
// protected output y through a subcomponent; nested components hold the eliminated members.
template Pass() {
    signal input i;
    signal output o;
    o <== i;
}

template Twice() {
    signal input i;
    signal output o;
    component a = Pass();
    component b = Pass();
    a.i <== i;
    b.i <== a.o;
    o <== b.o;
}

template CrossAlias() {
    signal input p;
    signal input q;
    signal input r;
    signal output x;
    signal output y;
    signal output z;
    component t = Twice();
    t.i <== p;
    x <== t.o;
    component u = Pass();
    u.i <== q;
    y <== u.o;
    component v = Pass();
    v.i <== r * u.o;
    z <== v.o + t.o;
}

component main {public [p]} = CrossAlias();
