pragma circom 2.2.3;

// Block scopes, shadowed variables in nested blocks and unbraced branches.
template Scopes(n) {
    signal input a;
    signal output o[3];
    var v = 2;
    {
        var w = v + 1;
        v = w * 2;
    }
    if (n > 1) v = v + 1; else v = v - 1;
    if (n > 5)
        v = 0;
    else if (n > 2)
        v = v * 10;
    else
        v = v * 100;
    o[0] <== a * v;
    var i = 0;
    while (i < n) {
        var t = i * i;
        v += t;
        i++;
    }
    o[1] <== a * v;
    for (i = n; i > 0; i--) v -= 1;
    o[2] <== a * v;
}

component main = Scopes(3);
